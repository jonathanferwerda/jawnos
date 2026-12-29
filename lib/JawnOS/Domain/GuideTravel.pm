package subs;

# The Guide's travel answers: where the recorded fixes put the person, and
# what the Travel window's own ground holds - the measured places (a home
# plate per app), the route through them today, the trips their fixes were
# filed under, the branch searches cached from the map, and the home-plate
# duties a departure or arrival triggers. Read-only and bounded.
#
# This does not duplicate the neighbours that already own their spoken
# shapes: the place funnel owns "where am I" and "where did I go today",
# TravelVoice owns "where was I at 3pm", the drive distance, the nearest
# place, a named place-to-place distance and "when did I last leave home",
# where_when owns a bare moment, and show_place opens the map. The travel
# fast path declines those exact shapes; this tool answers its closed modes
# when the model calls it. Weather at a place stays weather's and a
# person's visits stay history's: both decline here.
#
# Reads use the same sources the Travel window reads (the continent fixes,
# the home_plate and home_plate_duties settings, the appointments a track
# was filed under, and the home_plate_branches cache), shaped directly -
# the Manager helpers that read them live outside the cross-package
# contract a Domain sub may call into (t/49), as GuideMusic notes for its
# own sources.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);
use Time::Local qw(timelocal);

sub _guide_travel_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_travel_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_travel_name_key {
	my ($name) = @_;
	my $k = lc _guide_travel_clean($name);
	$k =~ s/[\x{2018}\x{2019}]/'/g;
	$k =~ s/[_\s]+/ /g;
	$k =~ s/^\s+|\s+$//g;
	return $k;
}

sub _guide_travel_when {
	my ($ms) = @_;
	return '' unless defined $ms && "$ms" =~ /^\d+$/;
	my $at = eval { localtime(int($ms / 1000))->strftime('%A, %B %d %Y at %I:%M%P') };
	return defined $at ? $at : '';
}

sub _guide_travel_clock {
	my ($ms) = @_;
	return '' unless defined $ms && "$ms" =~ /^\d+$/;
	my $at = eval { localtime(int($ms / 1000))->strftime('%I:%M %p') };
	return defined $at ? $at : '';
}

# The moment an answer is read at: epoch milliseconds, capped at now the
# way help_where caps it, so a future moment reads as the newest fix.
sub _guide_travel_moment {
	my ($args) = @_;
	my $now = eval { &subs::rightNow() } || 0;
	my $raw = _guide_travel_clean($args->{'when'});
	$raw = _guide_travel_clean($args->{'timestamp'}) unless length $raw;
	if ($raw =~ /^(\d{10,})$/) {
		my $ms = 0 + $1;
		return ($ms > $now && $now > 0) ? $now : $ms;
	}
	if ($raw =~ /^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?$/) {
		my ($y, $mo, $d, $h, $mi, $s) = ($1, $2, $3, $4 // 12, $5 // 0, $6 // 0);
		return undef if $mo < 1 || $mo > 12 || $d < 1 || $d > 31 || $h > 23 || $mi > 59 || $s > 60;
		my $epoch = eval { timelocal($s, $mi, $h, $d, $mo - 1, $y) };
		return undef unless defined $epoch;
		my $ms = $epoch * 1000;
		return ($ms > $now && $now > 0) ? $now : $ms;
	}
	return $now > 0 ? $now : undef;
}

# The bounds of a named period, on the person's own calendar (period_bounds,
# as the place resolver reads it). Returns (begin, end, label); an empty
# period is the whole recorded track.
sub _guide_travel_period {
	my ($period, $now) = @_;
	my $p = lc _guide_travel_clean($period);
	$p =~ s/\s+/_/g;
	$now = eval { &subs::rightNow() } || 0 unless defined $now && "$now" =~ /^\d+$/;
	return (0, $now, 'overall') if $p eq '' || $p eq 'all' || $p eq 'all_time';
	my ($unit, $anchor, $label);
	if    ($p eq 'today')                    { ($unit, $anchor, $label) = ('day',   $now,                 'today'); }
	elsif ($p eq 'yesterday')                { ($unit, $anchor, $label) = ('day',   $now - 86400000,      'yesterday'); }
	elsif ($p eq 'this_week' || $p eq 'week') { ($unit, $anchor, $label) = ('week',  $now,                 'this week'); }
	elsif ($p eq 'last_week')                { ($unit, $anchor, $label) = ('week',  $now - 7 * 86400000,  'last week'); }
	elsif ($p eq 'this_month' || $p eq 'month') { ($unit, $anchor, $label) = ('month', $now,              'this month'); }
	elsif ($p eq 'last_month')               { ($unit, $anchor, $label) = ('month', $now - 30 * 86400000, 'last month'); }
	else { return (); }
	my ($begin, $end) = eval { &subs::period_bounds($unit, $anchor) };
	return () unless defined $begin && defined $end;
	return ($begin, $end, $label);
}

sub _guide_travel_fixes {
	my ($begin, $end, $order) = @_;
	$order = 'asc' unless defined $order && $order eq 'desc';
	my $rows = eval {
		&subs::db_query(
			"select app, latitude, longitude, timestamp, uuid from continent where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and latitude is not null and latitude != '' and longitude is not null and longitude != '' order by cast(timestamp as integer) $order limit 5000",
			$begin, $end)->hashes;
	} || [];
	my @fixes;
	foreach my $r (@{$rows}) {
		next unless ref $r eq 'HASH';
		my $lat = _guide_travel_num($r->{'latitude'});
		my $lon = _guide_travel_num($r->{'longitude'});
		my $ts  = _guide_travel_num($r->{'timestamp'});
		next unless defined $lat && defined $lon && defined $ts && $lat >= -90 && $lat <= 90 && $lon >= -180 && $lon <= 180;
		push @fixes, { app => ($r->{'app'} // ''), lat => $lat, lon => $lon, timestamp => int($ts), uuid => ($r->{'uuid'} // '') };
	}
	return \@fixes;
}

sub _guide_travel_fix_at {
	my ($moment) = @_;
	my $now = eval { &subs::rightNow() } || $moment;
	$moment = $now if defined $moment && $moment > $now && $now > 0;
	my $fixes = _guide_travel_fixes(0, $moment, 'desc');
	return $fixes->[0];
}

# The measured places: one home plate per app, the ground a person can be
# at. A hidden app is not named, as the Travel view does not draw it.
sub _guide_travel_places {
	my $rows = eval {
		&subs::db_query("select app, value from settings where setting = 'home_plate' and app is not null and app != '' limit 400")->hashes;
	} || [];
	my (@places, %seen);
	foreach my $r (@{$rows}) {
		next unless ref $r eq 'HASH';
		my $app = _guide_travel_clean($r->{'app'});
		next unless length $app;
		my $hidden = eval { &subs::app_hidden_now($app) } || 0;
		next if $hidden;
		my $plate = eval { decode_json($r->{'value'} // '') } || {};
		next unless ref $plate eq 'HASH';
		my $anchor = eval { &subs::plate_anchor($plate) };
		next unless $anchor && defined $anchor->{'lat'} && defined $anchor->{'lon'};
		my $key = $app . '|' . $anchor->{'lat'} . '|' . $anchor->{'lon'};
		next if $seen{$key}++;
		push @places, {
			app => $app,
			name => ((eval { &subs::format_name($app) }) || $app),
			lat => 0 + $anchor->{'lat'},
			lon => 0 + $anchor->{'lon'},
			plate => $plate,
		};
	}
	return \@places;
}

# The house's own plate, in the order the older spellings were written.
sub _guide_travel_home_plate {
	my $row = eval {
		&subs::db_query(
			"select app, value from settings where setting = 'home_plate' and app in ('home','me','house') and value is not null and value != '' order by case app when 'home' then 0 when 'me' then 1 else 2 end, cast(server_time as integer) desc limit 1"
		)->hashes->[0];
	};
	return undef unless $row && defined $row->{'value'} && length $row->{'value'};
	my $plate = eval { decode_json($row->{'value'}) };
	return (ref $plate eq 'HASH' && %{$plate}) ? $plate : undef;
}

sub _guide_travel_home_anchor {
	my $plate = _guide_travel_home_plate();
	my $anchor = $plate ? eval { &subs::plate_anchor($plate) } : undef;
	return undef unless $anchor && defined $anchor->{'lat'} && defined $anchor->{'lon'};
	return { app => 'home', name => 'home', lat => 0 + $anchor->{'lat'}, lon => 0 + $anchor->{'lon'} };
}

sub _guide_travel_current_anchor {
	my ($moment) = @_;
	my $fix = _guide_travel_fix_at($moment);
	if ($fix) {
		return { app => '', name => 'where you are', lat => $fix->{'lat'}, lon => $fix->{'lon'} };
	}
	return _guide_travel_home_anchor();
}

# One measured place from the candidates a name matched. An exact app name
# wins; a single partial match is read; two are ambiguous (the TravelVoice
# rule). Returns ({anchor}, []) or (undef, [candidates]).
sub _guide_travel_pick {
	my ($candidates, $name) = @_;
	my $key = _guide_travel_name_key($name);
	return (undef, []) unless ref $candidates eq 'ARRAY' && @{$candidates} && length $key;
	my @exact = grep { _guide_travel_name_key($_->{'app'}) eq $key || _guide_travel_name_key($_->{'name'}) eq $key } @{$candidates};
	return ($exact[0], []) if @exact == 1;
	return (undef, \@exact) if @exact > 1;
	my @part = grep {
		my $app = _guide_travel_name_key($_->{'app'});
		length $app && (index($app, $key) >= 0 || index($key, $app) >= 0);
	} @{$candidates};
	return ($part[0], []) if @part == 1;
	return (undef, \@part);
}

# A place name to a point: home, here, or a measured place. A place that
# exists only as tracked fixes is read at the mean of its fixes, as
# TravelVoice reads it. Returns ({...}) or ({ambiguous => [...]}) or undef.
sub _guide_travel_anchor {
	my ($name, $moment) = @_;
	my $n = _guide_travel_name_key($name);
	return undef unless length $n;
	if ($n eq 'home' || $n eq 'house') {
		return _guide_travel_home_anchor();
	}
	if ($n eq 'here' || $n eq 'me' || $n eq 'my location' || $n eq 'where i am') {
		return _guide_travel_current_anchor($moment);
	}
	my $places = _guide_travel_places();
	my ($hit, $amb) = _guide_travel_pick($places, $name);
	return $hit if $hit;
	return { ambiguous => $amb } if $amb && @{$amb} > 1;
	my $like = '%' . join('%', split /\s+/, $n) . '%';
	my $fixes = eval {
		&subs::db_query(
			"select app, latitude, longitude from continent where app like ? and latitude is not null and latitude != '' and longitude is not null and longitude != '' limit 300",
			$like)->hashes;
	} || [];
	my %sum;
	foreach my $r (@{$fixes}) {
		next unless ref $r eq 'HASH';
		my $app = _guide_travel_clean($r->{'app'});
		next unless length $app;
		my $lat = _guide_travel_num($r->{'latitude'});
		my $lon = _guide_travel_num($r->{'longitude'});
		next unless defined $lat && defined $lon;
		$sum{$app}{'n'}++;
		$sum{$app}{'lat'} += $lat;
		$sum{$app}{'lon'} += $lon;
	}
	my @candidates;
	foreach my $app (keys %sum) {
		push @candidates, {
			app => $app,
			name => ((eval { &subs::format_name($app) }) || $app),
			lat => $sum{$app}{'lat'} / $sum{$app}{'n'},
			lon => $sum{$app}{'lon'} / $sum{$app}{'n'},
		};
	}
	my ($fix_hit, $fix_amb) = _guide_travel_pick(\@candidates, $name);
	return $fix_hit if $fix_hit;
	return { ambiguous => $fix_amb } if $fix_amb && @{$fix_amb} > 1;
	return undef;
}

sub _guide_travel_metres {
	my ($from, $to) = @_;
	return undef unless $from && $to && defined $from->{'lat'} && defined $to->{'lat'};
	my $off = eval { &subs::geodesic_offset($from->{'lat'}, $from->{'lon'}, $to->{'lat'}, $to->{'lon'}) };
	return undef unless $off && defined $off->{'metres'};
	return 0 + $off->{'metres'};
}

sub _guide_travel_distance_words {
	my ($metres) = @_;
	my $words = eval { &subs::travel_distance_phrase($metres) };
	return $words if defined $words && length $words;
	return sprintf('%.0f m', $metres) if defined $metres && $metres < 950;
	return sprintf('%.1f km', $metres / 1000) if defined $metres;
	return '';
}

# The nearest measured place to a point, within the same 150 m the house
# uses to name a fix. Returns ({place, metres}) or undef.
sub _guide_travel_named_place {
	my ($lat, $lon) = @_;
	my ($best, $best_m);
	foreach my $place (@{ _guide_travel_places() }) {
		my $m = _guide_travel_metres({ lat => $lat, lon => $lon }, $place);
		next unless defined $m;
		if (!defined $best_m || $m < $best_m) { ($best, $best_m) = ($place, $m); }
	}
	return undef unless $best && defined $best_m && $best_m <= 150;
	return { place => $best, metres => $best_m };
}

sub _guide_travel_nearest_place {
	my ($lat, $lon, $exclude_app) = @_;
	my ($best, $best_m);
	foreach my $place (@{ _guide_travel_places() }) {
		next if defined $exclude_app && length $exclude_app && ($place->{'app'} // '') eq $exclude_app;
		my $m = _guide_travel_metres({ lat => $lat, lon => $lon }, $place);
		next unless defined $m;
		if (!defined $best_m || $m < $best_m) { ($best, $best_m) = ($place, $m); }
	}
	return undef unless $best;
	return { place => $best, metres => $best_m };
}

sub _guide_travel_where_speech {
	my ($fix, $verb) = @_;
	return undef unless $fix;
	my $when = _guide_travel_when($fix->{'timestamp'});
	my $named = _guide_travel_named_place($fix->{'lat'}, $fix->{'lon'});
	if ($named) {
		my $name = _guide_travel_clean($named->{'place'}->{'name'});
		my $speech = $verb . ' at ' . $name;
		$speech .= ', about ' . _guide_travel_distance_words($named->{'metres'}) . ' away'
			if defined $named->{'metres'};
		$speech .= ', at ' . $when if length $when;
		return $speech . '.';
	}
	my $speech = $verb . ' near ' . $fix->{'lat'} . ', ' . $fix->{'lon'};
	$speech .= ' at ' . $when if length $when;
	return $speech . '.';
}

sub _guide_travel_trips {
	my ($begin, $end) = @_;
	my $appts = eval {
		&subs::db_query(
			"select uuid, app, timestamp from appointments where (cast(timestamp as integer) between ? and ?) or (cast(stop_timestamp as integer) between ? and ?) or (((stop_timestamp is null or stop_timestamp = '') or cast(stop_timestamp as integer) > ?) and type in ('start','record') and cast(timestamp as integer) > 0 and cast(timestamp as integer) <= ?)",
			$begin, $end, $begin, $end, $begin, $end)->hashes;
	} || [];
	my %appt;
	foreach my $a (@{$appts}) {
		next unless ref $a eq 'HASH' && defined $a->{'uuid'} && length $a->{'uuid'};
		$appt{ $a->{'uuid'} } = $a;
	}
	# A filed fix carries its appointment's uuid as a prefix; a fix with no
	# appointment is not part of a trip (the Travel viewer's own rule).
	my %by_appt;
	foreach my $fix (@{ _guide_travel_fixes($begin, $end, 'asc') }) {
		my $uuid = $fix->{'uuid'} // '';
		next unless length $uuid;
		my $owner = '';
		if ($appt{$uuid}) { $owner = $uuid; }
		else {
			my $pos = 0;
			while (($pos = index($uuid, '-', $pos)) >= 0) {
				my $cand = substr($uuid, 0, $pos);
				if ($appt{$cand}) { $owner = $cand; last; }
				$pos++;
			}
		}
		next unless length $owner;
		push @{ $by_appt{$owner} }, $fix;
	}
	my @trips;
	foreach my $uuid (keys %by_appt) {
		my $a = $appt{$uuid};
		my $app = _guide_travel_clean($a->{'app'});
		$app = _guide_travel_clean($by_appt{$uuid}[0]->{'app'}) unless length $app;
		push @trips, {
			uuid => $uuid,
			app => $app,
			name => ((eval { &subs::format_name($app) }) || $app),
			at => _guide_travel_num($a->{'timestamp'}),
			fixes => scalar @{ $by_appt{$uuid} },
		};
	}
	@trips = sort { ($a->{'at'} // 0) <=> ($b->{'at'} // 0) } @trips;
	return \@trips;
}

sub _guide_travel_duties {
	my $rows = eval {
		&subs::db_query("select app, value from settings where setting = 'home_plate_duties' and app is not null and app != '' limit 400")->hashes;
	} || [];
	my @out;
	foreach my $r (@{$rows}) {
		next unless ref $r eq 'HASH';
		my $app = _guide_travel_clean($r->{'app'});
		next unless length $app;
		my $list = eval { decode_json($r->{'value'} // '') } || [];
		$list = [] unless ref $list eq 'ARRAY';
		my @duties;
		foreach my $d (@{$list}) {
			next unless ref $d eq 'HASH';
			push @duties, $d;
		}
		push @out, { app => $app, name => ((eval { &subs::format_name($app) }) || $app), duties => \@duties };
	}
	return \@out;
}

sub _guide_travel_branches_cached {
	my $rows = eval {
		&subs::db_query("select subcontext, data, server_time from cache where app = 'travel' and context = 'home_plate_branches' order by cast(server_time as integer) desc limit 50")->hashes;
	} || [];
	my @out;
	foreach my $r (@{$rows}) {
		next unless ref $r eq 'HASH';
		my $sub = _guide_travel_clean($r->{'subcontext'});
		my ($brand) = split /\|/, $sub;
		my $data = eval { decode_json($r->{'data'} // '') } || {};
		$data = {} unless ref $data eq 'HASH';
		my $branches = ref $data->{'branches'} eq 'ARRAY' ? $data->{'branches'} : [];
		my $first = (@{$branches} && ref $branches->[0] eq 'HASH') ? $branches->[0] : {};
		push @out, {
			brand => _guide_travel_clean($brand),
			count => scalar @{$branches},
			nearest => _guide_travel_clean($first->{'name'}),
			at => _guide_travel_num($r->{'server_time'}),
		};
	}
	return \@out;
}

# The Travel AI panel's own reads: the saved looks (TravelLook), the usual
# paths and the one-time spots (TravelPaths). These are the same facts the
# panel cites, so the Guide and the panel never disagree.
sub _guide_travel_looks {
	my $looks = eval { &subs::travel_look_list({ limit => 50 }) };
	return (ref $looks eq 'ARRAY') ? $looks : [];
}

# Name a spot by the nearest measured place when one is close, else plainly.
sub _guide_travel_spot_name {
	my ($lat, $lon) = @_;
	my $near = _guide_travel_nearest_place($lat, $lon);
	if ($near && defined $near->{'metres'} && $near->{'metres'} <= 200) {
		return _guide_travel_clean($near->{'place'}->{'name'});
	}
	return 'an unnamed spot';
}

# Answer one travel question. $args: mode (now, where_at, distance,
# travelled, nearest, places, most_visited, place, route, trips, branches,
# duties, counts, left_home, looks, usual_paths, once), place, from, q/search,
# period, when, count, timestamp, app, brand. Returns {ok, speech} or
# {ok => 0, error}.
sub guide_travel_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	# Declines with a reason: weather at a place is weather's, and a
	# person's visits are history's - neither is a travel read.
	if (length _guide_travel_clean($args->{'person'})) {
		return { ok => 0, error => 'A person\'s visits are history\'s, not travel\'s.' };
	}
	my $mode = lc _guide_travel_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'now' if $mode eq 'where' || $mode eq 'current' || $mode eq 'here' || $mode eq 'position';
	$mode = 'where_at' if $mode eq 'at' || $mode eq 'then' || $mode eq 'was' || $mode eq 'when';
	$mode = 'travelled' if $mode eq 'track' || $mode eq 'driven' || $mode eq 'distance_travelled';
	$mode = 'nearest' if $mode eq 'closest';
	$mode = 'places' if $mode eq 'list' || $mode eq 'known' || $mode eq 'visited';
	$mode = 'most_visited' if $mode eq 'most' || $mode eq 'popular';
	$mode = 'place' if $mode eq 'find' || $mode eq 'search' || $mode eq 'detail' || $mode eq 'named';
	$mode = 'route' if $mode eq 'day_route' || $mode eq 'journey' || $mode eq 'today_route';
	$mode = 'branches' if $mode eq 'branch' || $mode eq 'branch_searches';
	$mode = 'duties' if $mode eq 'leave_duty' || $mode eq 'plates' || $mode eq 'home_plates';
	$mode = 'counts' if $mode eq 'summary' || $mode eq 'status' || $mode eq 'totals';
	$mode = 'left_home' if $mode eq 'leave' || $mode eq 'last_left' || $mode eq 'departure';
	$mode = 'looks' if $mode eq 'look' || $mode eq 'saved_looks' || $mode eq 'saved_maps';
	$mode = 'usual_paths' if $mode eq 'usual' || $mode eq 'paths' || $mode eq 'usual_cells';
	$mode = 'once' if $mode eq 'one_time' || $mode eq 'once_spots' || $mode eq 'only_once';
	$mode = 'now' unless length $mode;
	return { ok => 0, error => 'Weather at a place is weather\'s, not travel\'s.' }
		if $mode eq 'weather';
	return { ok => 0, error => 'A person\'s visits are history\'s, not travel\'s.' }
		if $mode eq 'person' || $mode eq 'history';
	my %known = map { $_ => 1 } qw(now where_at distance travelled nearest places most_visited place route trips branches duties counts left_home looks usual_paths once);
	return { ok => 0, error => 'I could not read that travel question.' } unless $known{$mode};

	my $count = _guide_travel_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $now = _guide_travel_moment($args);
	my $period_arg = $args->{'period'} // '';
	my $place_arg = _guide_travel_clean($args->{'place'});
	$place_arg = _guide_travel_clean($args->{'q'} // $args->{'search'} // $args->{'app'} // '')
		unless length $place_arg;

	if ($mode eq 'now' || $mode eq 'where_at') {
		my $explicit = _guide_travel_clean($args->{'timestamp'}) . _guide_travel_clean($args->{'when'});
		if ($mode eq 'where_at' && !length($explicit)) {
			return { ok => 1, speech => 'What moment should I read - give me a timestamp?' };
		}
		my $moment = $mode eq 'where_at' ? _guide_travel_moment($args) : (_guide_travel_num($args->{'timestamp'}) // $now);
		$moment = $now if defined $moment && defined $now && $moment > $now;
		my $fix = defined $moment ? _guide_travel_fix_at($moment) : undef;
		return { ok => 1, speech => 'I have no place fix yet.' } unless $fix;
		my $verb = $mode eq 'where_at' ? 'You were' : 'You are';
		my $speech = _guide_travel_where_speech($fix, $verb);
		return { ok => 1, speech => defined $speech && length $speech ? $speech : 'I have no place fix yet.' };
	}

	if ($mode eq 'distance') {
		my $target_name = length $place_arg ? $place_arg : _guide_travel_clean($args->{'q'} // '');
		if (!length $target_name) {
			return { ok => 1, speech => 'Which place should I measure to?' };
		}
		my $to = _guide_travel_anchor($target_name, $now);
		if (!$to || $to->{'ambiguous'}) {
			if ($to && $to->{'ambiguous'} && @{$to->{'ambiguous'}}) {
				return { ok => 1, speech => 'More than one measured place matches ' . $target_name . ': ' . join(', ', map { $_->{'name'} } @{$to->{'ambiguous'}}) . '.' };
			}
			return { ok => 1, speech => 'I could not find one measured place called ' . $target_name . '.' };
		}
		my $from_arg = _guide_travel_clean($args->{'from'} // $args->{'source'} // '');
		my $from = length $from_arg ? _guide_travel_anchor($from_arg, $now) : _guide_travel_current_anchor($now);
		if (!$from || $from->{'ambiguous'}) {
			return { ok => 1, speech => 'I could not find one measured place called ' . $from_arg . '.' } if length $from_arg;
			return { ok => 1, speech => 'I have no place to measure from.' };
		}
		my $metres = _guide_travel_metres($from, $to);
		return { ok => 0, error => 'I could not measure that distance.' } unless defined $metres;
		my $to_name = ($to->{'app'} // '') eq 'home' ? 'Home' : _guide_travel_clean($to->{'name'} // $target_name);
		my $from_name = _guide_travel_clean($from->{'name'} // 'there');
		return { ok => 1, speech => $to_name . ' is about ' . _guide_travel_distance_words($metres) . ' from ' . $from_name . '.' };
	}

	if ($mode eq 'nearest') {
		my $anchor;
		my $exclude;
		my $anchor_name = length $place_arg ? $place_arg : _guide_travel_clean($args->{'from'} // '');
		if (length $anchor_name) {
			$anchor = _guide_travel_anchor($anchor_name, $now);
			if (!$anchor || $anchor->{'ambiguous'}) {
				return { ok => 1, speech => 'I could not find one measured place called ' . $anchor_name . '.' };
			}
			$exclude = $anchor->{'app'} // '';
		}
		else {
			$anchor = _guide_travel_current_anchor($now);
		}
		return { ok => 1, speech => 'I have no place to measure the nearest from.' } unless $anchor;
		my $best = _guide_travel_nearest_place($anchor->{'lat'}, $anchor->{'lon'}, $exclude);
		return { ok => 1, speech => 'No measured place is on the map yet.' } unless $best;
		return { ok => 1, speech => 'The nearest measured place is ' . $best->{'place'}->{'name'}
			. ', about ' . _guide_travel_distance_words($best->{'metres'}) . ' away.' };
	}

	if ($mode eq 'travelled') {
		my ($begin, $end, $label) = _guide_travel_period($period_arg, $now);
		return { ok => 0, error => 'I could not read that period.' } unless defined $begin;
		my $fixes = _guide_travel_fixes($begin, $end, 'asc');
		if (@{$fixes} < 2) {
			return { ok => 1, speech => 'No track is recorded ' . $label . '.' };
		}
		my $total = 0;
		my $prev;
		foreach my $fix (@{$fixes}) {
			if ($prev) {
				my $dt = ($fix->{'timestamp'} - $prev->{'timestamp'}) / 1000;
				my $m = _guide_travel_metres($prev, $fix);
				$total += $m if defined $m && $dt > 0 && $dt <= 900 && (($m / $dt)) <= (200 * 1000 / 3600);
			}
			$prev = $fix;
		}
		return { ok => 1, speech => 'You travelled about ' . _guide_travel_distance_words($total)
			. ' ' . $label . ' (' . scalar(@{$fixes}) . ' fixes).' };
	}

	if ($mode eq 'places') {
		my $query = _guide_travel_clean($args->{'q'} // $args->{'search'} // '');
		my ($period_label, $places);
		if (length _guide_travel_clean($period_arg)) {
			my ($begin, $end, $label) = _guide_travel_period($period_arg, $now);
			return { ok => 0, error => 'I could not read that period.' } unless defined $begin;
			$period_label = $label;
			my $measured = { map { $_->{'app'} => $_ } @{ _guide_travel_places() } };
			my $fixes = _guide_travel_fixes($begin, $end, 'desc');
			my @fix = grep { $measured->{ $_->{'app'} // '' } } @{$fixes};
			my $collapsed = eval { &subs::travel_collapse_places(\@fix, 50) } || [];
			my (%seen, @names);
			foreach my $row (@{$collapsed}) {
				my $name = $measured->{ $row->{'app'} }->{'name'};
				next unless defined $name && length $name && !$seen{$name}++;
				push @names, $name;
			}
			$places = \@names;
		}
		else {
			my @all = map { $_->{'name'} } sort { lc($a->{'name'}) cmp lc($b->{'name'}) } @{ _guide_travel_places() };
			$places = \@all;
			$period_label = '';
		}
		if (length $query) {
			my $key = _guide_travel_name_key($query);
			@{$places} = grep { index(_guide_travel_name_key($_), $key) >= 0 } @{$places};
		}
		return { ok => 1, speech => 'No measured places match.' } unless @{$places};
		my @shown = @{$places} > $count ? @{$places}[0 .. $count - 1] : @{$places};
		my $speech = (length $period_label ? ('Places visited ' . $period_label) : 'Measured places')
			. ' (' . scalar(@{$places}) . '): ' . join('; ', @shown);
		$speech .= '; and ' . (scalar(@{$places}) - $count) . ' more' if @{$places} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'most_visited') {
		my $measured = { map { $_->{'app'} => 1 } @{ _guide_travel_places() } };
		my $rows = eval {
			&subs::db_query(
				"select app from appointments where type = 'stop' and cast(timestamp as integer) <= ? order by cast(timestamp as integer) desc",
				$now)->hashes;
		} || [];
		my %visit_count;
		foreach my $r (@{$rows}) {
			next unless ref $r eq 'HASH';
			my $app = _guide_travel_clean($r->{'app'});
			next unless length $app && $measured->{$app};
			$visit_count{$app}++;
		}
		return { ok => 1, speech => 'No visits are recorded at a measured place.' } unless %visit_count;
		my @ranked = sort { $visit_count{$b} <=> $visit_count{$a} || lc($a) cmp lc($b) } keys %visit_count;
		my @top = @ranked > $count ? @ranked[0 .. $count - 1] : @ranked;
		my @spoken;
		foreach my $app (@top) {
			my $name = eval { &subs::format_name($app) } || $app;
			push @spoken, $name . ' (' . $visit_count{$app} . ($visit_count{$app} == 1 ? ' visit' : ' visits') . ')';
		}
		my $speech = 'Most visited places: ' . join('; ', @spoken);
		$speech .= '; and ' . (@ranked - $count) . ' more' if @ranked > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'place') {
		my $target_name = length $place_arg ? $place_arg : _guide_travel_clean($args->{'app'} // '');
		return { ok => 1, speech => 'Which measured place did you mean?' } unless length $target_name;
		my $place = _guide_travel_anchor($target_name, $now);
		if (!$place || $place->{'ambiguous'}) {
			if ($place && $place->{'ambiguous'} && @{$place->{'ambiguous'}}) {
				return { ok => 1, speech => 'More than one measured place matches ' . $target_name . ': ' . join(', ', map { $_->{'name'} } @{$place->{'ambiguous'}}) . '.' };
			}
			return { ok => 1, speech => 'I could not find one measured place called ' . $target_name . '.' };
		}
		my @parts;
		my $name = _guide_travel_clean($place->{'name'} // $target_name);
		push @parts, $name . ' is at ' . $place->{'lat'} . ', ' . $place->{'lon'};
		my $here = _guide_travel_current_anchor($now);
		my $m_here = $here ? _guide_travel_metres($here, $place) : undef;
		push @parts, 'about ' . _guide_travel_distance_words($m_here) . ' from where you are' if defined $m_here;
		my $home = _guide_travel_home_anchor();
		my $m_home = $home ? _guide_travel_metres($home, $place) : undef;
		push @parts, 'about ' . _guide_travel_distance_words($m_home) . ' from home'
			if defined $m_home && (($place->{'app'} // '') ne 'home');
		my $app = $place->{'app'} // '';
		if (length $app) {
			my $fixes = eval {
				&subs::db_query(
					"select timestamp from continent where app = ? and latitude is not null and latitude != '' order by cast(timestamp as integer) desc limit 5000",
					$app)->hashes;
			} || [];
			push @parts, scalar(@{$fixes}) . ' fixes recorded'
				if @{$fixes};
			my $last = @{$fixes} ? _guide_travel_when($fixes->[0]->{'timestamp'}) : '';
			push @parts, 'last fix ' . $last if length $last;
			my $visits = eval {
				&subs::db_query(
					"select count(*) as n from appointments where app = ? and type = 'stop'",
					$app)->hashes->[0];
			};
			my $n = $visits && defined $visits->{'n'} ? 0 + $visits->{'n'} : 0;
			push @parts, $n . ($n == 1 ? ' visit' : ' visits') if $n > 0;
		}
		return { ok => 1, speech => join('; ', @parts) . '.' };
	}

	if ($mode eq 'route') {
		my ($begin, $end, $label) = _guide_travel_period(length _guide_travel_clean($period_arg) ? $period_arg : 'today', $now);
		return { ok => 0, error => 'I could not read that period.' } unless defined $begin;
		my $measured = { map { $_->{'app'} => $_ } @{ _guide_travel_places() } };
		my $fixes = _guide_travel_fixes($begin, $end, 'asc');
		my @route;
		foreach my $fix (@{$fixes}) {
			my $place = $measured->{ $fix->{'app'} // '' };
			next unless $place;
			my $last = $route[-1];
			if ($last && ($last->{'app'} // '') eq ($fix->{'app'} // '')) {
				my $m = _guide_travel_metres($last, $fix);
				next if defined $m && $m <= 50;
			}
			push @route, { app => $fix->{'app'}, name => $place->{'name'}, lat => $fix->{'lat'}, lon => $fix->{'lon'}, timestamp => $fix->{'timestamp'} };
			last if @route >= 20;
		}
		return { ok => 1, speech => 'No measured places are recorded ' . $label . '.' } unless @route;
		my @spoken;
		foreach my $stop (@route) {
			my $row = $stop->{'name'};
			my $clock = _guide_travel_clock($stop->{'timestamp'});
			$row .= ' at ' . $clock if length $clock;
			push @spoken, $row;
		}
		return { ok => 1, speech => ucfirst($label) . ' route: ' . join(', then ', @spoken) . '.' };
	}

	if ($mode eq 'trips') {
		my ($begin, $end, $label) = _guide_travel_period($period_arg, $now);
		return { ok => 0, error => 'I could not read that period.' } unless defined $begin;
		my $trips = _guide_travel_trips($begin, $end);
		return { ok => 1, speech => 'No trips are recorded ' . $label . '.' } unless @{$trips};
		my @shown = @{$trips} > $count ? @{$trips}[0 .. $count - 1] : @{$trips};
		my @spoken;
		foreach my $trip (@shown) {
			my $row = $trip->{'name'};
			my $when = _guide_travel_when($trip->{'at'});
			$row .= ' at ' . $when if length $when;
			$row .= ' (' . $trip->{'fixes'} . ($trip->{'fixes'} == 1 ? ' fix' : ' fixes') . ')';
			push @spoken, $row;
		}
		my $speech = 'Trips ' . $label . ' (' . scalar(@{$trips}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@{$trips}) - $count) . ' more' if @{$trips} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'branches') {
		my $brand = _guide_travel_clean($args->{'brand'} // $args->{'q'} // $args->{'search'} // '');
		my $cached = _guide_travel_branches_cached();
		if (length $brand) {
			my $key = lc $brand;
			@{$cached} = grep { index(lc($_->{'brand'}), $key) >= 0 } @{$cached};
		}
		return { ok => 1, speech => 'No branch searches are cached.' } unless @{$cached};
		my @shown = @{$cached} > $count ? @{$cached}[0 .. $count - 1] : @{$cached};
		my @spoken;
		foreach my $row (@shown) {
			my $text = $row->{'brand'} . ': ' . $row->{'count'} . ($row->{'count'} == 1 ? ' branch' : ' branches');
			$text .= ', nearest ' . $row->{'nearest'} if length $row->{'nearest'};
			push @spoken, $text;
		}
		my $speech = 'Cached branch searches: ' . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@{$cached}) - $count) . ' more' if @{$cached} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'duties') {
		my $duties = _guide_travel_duties();
		my $total = 0;
		$total += scalar @{ $_->{'duties'} } foreach @{$duties};
		return { ok => 1, speech => 'No home-plate duties are set.' } unless $total;
		my @spoken;
		foreach my $row (@{$duties}) {
			next unless @{$row->{'duties'}};
			foreach my $d (@{$row->{'duties'}}) {
				my $text = $row->{'name'} . ': ' . _guide_travel_clean($d->{'action'} // 'duty');
				$text .= ' ' . _guide_travel_clean($d->{'placement'}) if length _guide_travel_clean($d->{'placement'} // '');
				push @spoken, $text;
				last if @spoken >= $count;
			}
			last if @spoken >= $count;
		}
		my $speech = 'Home-plate duties (' . $total . '): ' . join('; ', @spoken);
		$speech .= '; and ' . ($total - $count) . ' more' if $total > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'counts') {
		my ($begin, $end, $label) = _guide_travel_period($period_arg, $now);
		return { ok => 0, error => 'I could not read that period.' } unless defined $begin;
		my $fixes = _guide_travel_fixes($begin, $end, 'asc');
		my $places = _guide_travel_places();
		my $duties = _guide_travel_duties();
		my $duty_total = 0;
		$duty_total += scalar @{ $_->{'duties'} } foreach @{$duties};
		my $trips = _guide_travel_trips($begin, $end);
		return { ok => 1, speech => 'Travel holds ' . scalar(@{$fixes}) . ' fixes ' . $label
			. '; ' . scalar(@{$places}) . ' measured places; ' . $duty_total
			. ' home-plate duties; ' . scalar(@{$trips}) . ' trips ' . $label . '.' };
	}

	# looks: the saved Travel looks (one cache row per tile cell, kept a year
	# and refreshed on relook). An optional place narrows by the look's name.
	if ($mode eq 'looks') {
		my $looks = _guide_travel_looks();
		if (length $place_arg) {
			my $key = lc $place_arg;
			@{$looks} = grep { index(lc(_guide_travel_clean($_->{'name'} // '')), $key) >= 0 } @{$looks};
		}
		return { ok => 1, speech => 'No saved Travel looks yet.' } unless @{$looks};
		my @shown = @{$looks} > $count ? @{$looks}[0 .. $count - 1] : @{$looks};
		my @spoken;
		foreach my $look (@shown) {
			my $name = _guide_travel_clean($look->{'name'} // '');
			my $row = length $name ? $name : _guide_travel_clean($look->{'key'} // 'a looked cell');
			$row .= ' (' . (0 + ($look->{'fixes'} || 0)) . ' fixes';
			$row .= ', ' . (0 + ($look->{'visits'} || 0)) . ' visits' if $look->{'visits'};
			$row .= ') ' . ($look->{'placed'} ? 'over measured ground' : 'unplaced');
			push @spoken, $row;
		}
		my $speech = 'Saved looks (' . scalar(@{$looks}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@{$looks}) - $count) . ' more' if @{$looks} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	# usual_paths and once: the derived TravelPaths summary, named by the
	# nearest measured place so a spoken answer never shows a raw coordinate.
	if ($mode eq 'usual_paths' || $mode eq 'once') {
		my $summary = eval { &subs::travel_paths_summary({ now => $now }) } || {};
		$summary = {} unless ref $summary eq 'HASH';
		if ($mode eq 'usual_paths') {
			my $cells = ref $summary->{'usual_cells'} eq 'ARRAY' ? $summary->{'usual_cells'} : [];
			return { ok => 1, speech => 'No usual paths are derived from the recorded fixes yet.' } unless @{$cells};
			my @shown = @{$cells} > $count ? @{$cells}[0 .. $count - 1] : @{$cells};
			my @spoken;
			foreach my $c (@shown) {
				next unless ref $c eq 'HASH';
				push @spoken, _guide_travel_spot_name($c->{'lat'}, $c->{'lon'}) . ' (' . (0 + ($c->{'days'} || 0)) . ' days)';
			}
			my $speech = 'Usual paths (' . scalar(@{$cells}) . '): ' . join('; ', @spoken);
			$speech .= '; and ' . (scalar(@{$cells}) - $count) . ' more' if @{$cells} > $count;
			return { ok => 1, speech => $speech . '.' };
		}
		my $once = ref $summary->{'once'} eq 'ARRAY' ? $summary->{'once'} : [];
		return { ok => 1, speech => 'No one-time spots are derived from the recorded fixes yet.' } unless @{$once};
		my @shown = @{$once} > $count ? @{$once}[0 .. $count - 1] : @{$once};
		my @spoken;
		foreach my $spot (@shown) {
			next unless ref $spot eq 'HASH';
			push @spoken, _guide_travel_spot_name($spot->{'lat'}, $spot->{'lon'});
		}
		my $speech = 'One-time spots (' . scalar(@{$once}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (scalar(@{$once}) - $count) . ' more' if @{$once} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	# left_home: the newest inside-to-outside crossing of the home plate in
	# the last thirty days (TravelVoice's own rule).
	my $plate = _guide_travel_home_plate();
	return { ok => 1, speech => 'No home plate is set, so I cannot read a departure.' } unless $plate;
	my $fixes = _guide_travel_fixes($now - 30 * 86400000, $now, 'asc');
	my ($inside, $left);
	foreach my $fix (@{$fixes}) {
		my $here = 0;
		$here = 1 if eval { &subs::plate_contains($plate, $fix->{'lat'}, $fix->{'lon'}) };
		if (!$here) {
			my $reach = eval { &subs::plate_reach_km($plate) } || 0;
			if ($reach > 0) {
				my $km = eval { &subs::plate_distance_km($plate, $fix->{'lat'}, $fix->{'lon'}) };
				$here = 1 if defined $km && $km <= $reach;
			}
		}
		$left = $fix->{'timestamp'} if defined $inside && $inside && !$here;
		$inside = $here;
	}
	return { ok => 1, speech => 'No departure from home is recorded in the last thirty days.' } unless defined $left;
	my $when = _guide_travel_when($left);
	return { ok => 1, speech => 'You last left home on ' . $when . '.' } if length $when;
	return { ok => 1, speech => 'No departure from home is recorded in the last thirty days.' };
}

# The measured places a person can be at, read-only for the native Travel
# screen. Wraps the spoken answer's own place rule (_guide_travel_places).
sub travel_place_list {
	my $places = _guide_travel_places();
	$places = [] unless ref $places eq 'ARRAY';
	my @out;
	foreach my $p (@{ $places }) {
		next unless ref $p eq 'HASH';
		my $app = defined $p->{'app'} ? "$p->{'app'}" : '';
		my $name = defined $p->{'name'} && length "$p->{'name'}" ? "$p->{'name'}" : $app;
		next unless length $name;
		push @out, {
			app => $app,
			name => $name,
			lat => defined $p->{'lat'} ? 0 + $p->{'lat'} : 0,
			lon => defined $p->{'lon'} ? 0 + $p->{'lon'} : 0,
		};
	}
	return \@out;
}

# Trips (an appointment with filed position fixes) in an epoch-ms window;
# newest first for the native Travel screen. Wraps _guide_travel_trips.
sub travel_trip_list {
	my ($begin, $end) = @_;
	my $now = eval { &subs::rightNow() } || time() * 1000;
	$end = $now unless defined $end && "$end" =~ /^-?\d+$/;
	$begin = $end - 30 * 86400 * 1000 unless defined $begin && "$begin" =~ /^-?\d+$/;
	my $trips = _guide_travel_trips($begin, $end);
	$trips = [] unless ref $trips eq 'ARRAY';
	my @out;
	foreach my $t (@{ $trips }) {
		next unless ref $t eq 'HASH';
		my $name = defined $t->{'name'} ? "$t->{'name'}" : '';
		$name = defined $t->{'app'} ? "$t->{'app'}" : '' unless length $name;
		push @out, {
			uuid => defined $t->{'uuid'} ? "$t->{'uuid'}" : '',
			app => defined $t->{'app'} ? "$t->{'app'}" : '',
			name => $name,
			at => defined $t->{'at'} ? int($t->{'at'}) : 0,
			fixes => int($t->{'fixes'} || 0),
		};
	}
	return [ reverse @out ];
}

# One trip's route and nearest-place detail for the native Travel screen,
# inside the same [begin, end) window as travel_trip_list. Wraps the spoken
# answer's own fix and place readers.
sub travel_trip_detail {
	my ($uuid, $begin, $end) = @_;
	$uuid = defined $uuid && !ref $uuid ? "$uuid" : '';
	return { ok => 0, error => 'No trip chosen.', uuid => '', points => [] } unless length $uuid;
	my $now = eval { &subs::rightNow() } || time() * 1000;
	$end = $now unless defined $end && "$end" =~ /^-?\d+$/;
	$begin = $end - 30 * 86400 * 1000 unless defined $begin && "$begin" =~ /^-?\d+$/;
	my $trips = travel_trip_list($begin, $end);
	my ($trip) = grep { ref $_ eq 'HASH' && ($_->{'uuid'} // '') eq $uuid } @{ ref $trips eq 'ARRAY' ? $trips : [] };
	return { ok => 0, error => 'That trip is not in this window.', uuid => $uuid, points => [] } unless $trip;
	my @fixes;
	foreach my $fix (@{ _guide_travel_fixes($begin, $end, 'asc') }) {
		next unless ref $fix eq 'HASH';
		my $fuuid = $fix->{'uuid'} // '';
		next unless $fuuid eq $uuid || index($fuuid, $uuid . '-') == 0;
		push @fixes, $fix;
	}
	my (@points, @places, $metres, $prev);
	foreach my $fix (@fixes) {
		my $lat = $fix->{'lat'};
		my $lon = $fix->{'lon'};
		my $near = _guide_travel_nearest_place($lat, $lon);
		my $place = $near ? _guide_travel_clean($near->{'place'}->{'name'}) : '';
		my $place_metres = $near ? $near->{'metres'} : undef;
		if ($prev) {
			my $m = _guide_travel_metres($prev, $fix);
			$metres += $m if defined $m;
		}
		$prev = $fix;
		push @points, {
			lat => $lat,
			lon => $lon,
			at => int($fix->{'timestamp'} || 0),
			place => $place,
			place_metres => (defined $place_metres ? int($place_metres) : 0),
		};
		push @places, $place if length $place && (!@places || $places[-1] ne $place);
	}
	my $distance = defined $metres ? $metres : 0;
	return {
		ok => 1,
		uuid => $uuid,
		app => $trip->{'app'} // '',
		name => $trip->{'name'} // '',
		at => int($trip->{'at'} || 0),
		fixes => scalar @fixes,
		distance_metres => int($distance),
		distance_text => _guide_travel_distance_words($distance),
		points => \@points,
		places => \@places,
	};
}

1;
