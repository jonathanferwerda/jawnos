package subs;

# Travel depth: the distance, nearest-place, named-moment and departure
# questions the place resolver leaves for a later pass. The fast path calls this
# after recall and before weather/place/history, so "how far did I drive today"
# is not read as a visit and "where was I last Tuesday at 3pm" is read as a
# moment rather than as "where am I".
#
# This is a natural-language funnel in front of the Guide, not a command parser:
# each intent accepts several phrasings, and a question that is ambiguous or has
# no rows behind it returns undef so the Guide keeps the turn. Reuse over
# reimplementation: the position reader is Manager::help_where, the distance is
# Manager::help_distance_km, and the ground is lib/JawnOS/Domain/Plates.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';

use Time::Local qw(timelocal);
use Mojo::JSON qw(decode_json);

my @TRAVEL_WEEKDAY_NAME = qw(sunday monday tuesday wednesday thursday friday saturday);
my %TRAVEL_WEEKDAY = map { $TRAVEL_WEEKDAY_NAME[$_] => $_ } 0 .. 6;

# ---------------------------------------------------------------- the entry

# The spoken travel resolver. Returns { handled => 1, kind => 'travel',
# mode => ..., speech => '...' } for a question it can answer from the fixes,
# the plates and the person's own rows, and undef for everything else. Its
# caller is voice_funnel_fast; the Guide's travel action and the
# /manager/help/travel route build the same sentences and read this answer.
sub voice_travel_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	return undef unless length $low;
	my $device = $meta->{'chip_id'} // '';
	my $now = &subs::rightNow();

	my $where = &_travel_where_answer($low, $device, $now);
	return $where if $where;
	my $drive = &_travel_drive_answer($low, $now);
	return $drive if $drive;
	my $leave = &_travel_leave_answer($low, $now);
	return $leave if $leave;
	my $nearest = &_travel_nearest_answer($low, $device, $now);
	return $nearest if $nearest;
	my $distance = &_travel_place_distance_answer($low, $device, $now);
	return $distance if $distance;
	return undef;
}

# ---------------------------------------------------------------- where, then

# "where was I last Tuesday at 3pm" / "where was I yesterday afternoon": the
# moment is read first, then Manager::help_where returns the newest fix at or
# before it. A question with no day or no clock time is ambiguous and stays
# with the Guide.
sub _travel_where_answer($low, $device, $now) {
	# "where did I end up yesterday afternoon" is the same question as "where
	# was I"; the day-and-clock rule below still applies, so a bare "where did
	# I end up yesterday" (no clock) stays undef and the place resolver keeps its
	# whole-day "where did I go" turn.
	return undef unless $low =~ /\bwhere\b/ && $low =~ /\b(?:i|we)\b/
		&& ($low =~ /\b(?:was|were)\b/
			|| $low =~ /\b(?:did|do)\s+(?:i|we)\s+(?:end|wind)\s+up\b/);
	my $target = &_travel_when_moment($low, $now);
	return undef unless defined $target;
	my $r = eval { &Manager::help_where($target) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'found'};
	my $at = (defined $r->{'at'} && length $r->{'at'})
		? $r->{'at'}
		: eval { &subs::_voice_funnel_when($target) } || '';
	my $speech;
	if (defined $r->{'place'} && length $r->{'place'}) {
		$speech = 'You were at ' . $r->{'place'};
		$speech .= ', about ' . &_travel_distance_words($r->{'place_km'}) . ' away'
			if defined $r->{'place_km'} && $r->{'place_km'} =~ /^-?\d+(?:\.\d+)?$/;
		$speech .= ', at ' . $at . '.';
	}
	elsif (defined $r->{'latitude'} && defined $r->{'longitude'}) {
		$speech = 'You were near ' . $r->{'latitude'} . ', ' . $r->{'longitude'} . ' at ' . $at . '.';
	}
	else {
		return undef;
	}
	return { handled => 1, kind => 'travel', mode => 'where', when => $target, speech => $speech };
}

# A clock time in the question: "3pm", "3:30 pm", "at 15:30". Returns
# (hour, minute, 1) or an empty list when no clock is named.
sub _travel_clock($low) {
	my ($hour, $min);
	if ($low =~ /\b(\d{1,2}):(\d{2})\s*(am|pm)\b/) {
		($hour, $min) = ($1 + 0, $2 + 0);
		if ($3 eq 'pm' && $hour < 12) { $hour += 12; }
		elsif ($3 eq 'am' && $hour == 12) { $hour = 0; }
	}
	elsif ($low =~ /\b(\d{1,2})\s*(am|pm)\b/) {
		($hour, $min) = ($1 + 0, 0);
		if ($2 eq 'pm' && $hour < 12) { $hour += 12; }
		elsif ($2 eq 'am' && $hour == 12) { $hour = 0; }
	}
	elsif ($low =~ /\bat\s+(\d{1,2}):(\d{2})\b/) {
		($hour, $min) = ($1 + 0, $2 + 0);
	}
	else {
		return;
	}
	return if $hour > 23 || $min > 59;
	return ($hour, $min, 1);
}

# The moment a "where was I" question names, in epoch milliseconds. It needs
# both a day (today, yesterday, last/this/named weekday, an ISO date) and a
# time (a clock or morning/afternoon/evening/night/noon/midnight); either alone
# is ambiguous, so it returns undef.
sub _travel_when_moment($low, $now) {
	my ($hour, $min, $clock) = &_travel_clock($low);
	unless ($clock) {
		if    ($low =~ /\bmorning\b/)   { ($hour, $min, $clock) = (9,  0, 1); }
		elsif ($low =~ /\bafternoon\b/) { ($hour, $min, $clock) = (15, 0, 1); }
		elsif ($low =~ /\bevening\b/)   { ($hour, $min, $clock) = (19, 0, 1); }
		elsif ($low =~ /\b(?:night|tonight)\b/) { ($hour, $min, $clock) = (21, 0, 1); }
		elsif ($low =~ /\bnoon\b/)      { ($hour, $min, $clock) = (12, 0, 1); }
		elsif ($low =~ /\bmidnight\b/)  { ($hour, $min, $clock) = (0,  0, 1); }
	}
	return undef unless $clock;
	my @day = localtime($now / 1000);
	my ($year, $mon, $mday) = @day[5, 4, 3];
	my $day_found = 0;
	if ($low =~ /\byesterday\b/) {
		($year, $mon, $mday) = (localtime(($now - 86400000) / 1000))[5, 4, 3];
		$day_found = 1;
	}
	elsif ($low =~ /\btoday\b/) {
		$day_found = 1;
	}
	elsif ($low =~ /\b(last|this)\s+(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b/) {
		my ($which, $word) = ($1, $2);
		my $want = $TRAVEL_WEEKDAY{$word};
		my $have = $day[6];
		my $back = ($have - $want + 7) % 7;
		$back = 7 if $back == 0 && $which eq 'last';
		($year, $mon, $mday) = (localtime(($now - $back * 86400000) / 1000))[5, 4, 3];
		$day_found = 1;
	}
	elsif ($low =~ /\b(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b/) {
		my $want = $TRAVEL_WEEKDAY{$1};
		my $have = $day[6];
		my $back = ($have - $want + 7) % 7;
		if ($back == 0) {
			my $same = eval { timelocal(0, $min, $hour, $mday, $mon, $year) };
			$back = 7 if defined $same && $same * 1000 > $now;
		}
		($year, $mon, $mday) = (localtime(($now - $back * 86400000) / 1000))[5, 4, 3];
		$day_found = 1;
	}
	elsif ($low =~ /\b(\d{4})-(\d{2})-(\d{2})\b/) {
		($year, $mon, $mday) = ($1 - 1900, $2 - 1, $3 + 0);
		$day_found = 1;
	}
	return undef unless $day_found;
	my $epoch = eval { timelocal(0, $min, $hour, $mday, $mon, $year) };
	return defined $epoch ? $epoch * 1000 : undef;
}

# ---------------------------------------------------------------- drive distance

# "how far did I drive today" / "how many km did I drive this week". The fixes
# are the drive app's own rows; a step is only counted when the two fixes are
# close in time and at a driving pace, so a parked device's jitter is not a
# journey. No fixes in the period returns undef.
sub _travel_drive_answer($low, $now) {
	return undef unless $low =~ /\b(?:how\s+far|how\s+many\s+(?:km|kilomet(?:er|re)s?|miles?))\b/;
	return undef unless $low =~ /\b(?:drive|drove|drives|driving|driven)\b/;
	my ($unit, $anchor, $label);
	if    ($low =~ /\byesterday\b/)  { ($unit, $anchor, $label) = ('day',   $now - 86400000, 'yesterday'); }
	elsif ($low =~ /\btoday\b/)      { ($unit, $anchor, $label) = ('day',   $now, 'today'); }
	elsif ($low =~ /\blast\s+week\b/) { ($unit, $anchor, $label) = ('week',  $now - 7 * 86400000, 'last week'); }
	elsif ($low =~ /\bthis\s+week\b/) { ($unit, $anchor, $label) = ('week',  $now, 'this week'); }
	elsif ($low =~ /\blast\s+month\b/) { ($unit, $anchor, $label) = ('month', $now - 30 * 86400000, 'last month'); }
	elsif ($low =~ /\bthis\s+month\b/) { ($unit, $anchor, $label) = ('month', $now, 'this month'); }
	else { return undef; }
	my ($begin, $end) = &subs::period_bounds($unit, $anchor);
	return undef unless defined $begin && defined $end;
	my ($km, $fixes) = &_travel_track_km('drive', $begin, $end, 200, 900);
	return undef unless $fixes >= 2;
	return {
		handled => 1, kind => 'travel', mode => 'drive', period => $label,
		km => $km, fixes => $fixes,
		speech => 'You drove ' . &_travel_distance_words($km) . ' ' . $label . '.',
	};
}

# The distance along one app's fixes between two moments. Mirrors the walk
# helper in Manager::Part28, but scoped to an app and paced for a vehicle: a
# step over the maximum gap or speed is a pause or a jump, not a drive.
sub _travel_track_km($app, $start, $end, $max_speed, $max_gap) {
	my $rows = eval {
		&subs::db_query(
			"select latitude, longitude, timestamp from continent where app = ? and cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and latitude is not null and latitude != '' order by cast(timestamp as integer) asc",
			$app, $start, $end)->hashes;
	} || [];
	my ($total, $prev, $fixes) = (0, undef, 0);
	foreach my $r ( @{$rows} ) {
		next unless defined $r->{'latitude'} && $r->{'latitude'} =~ /^-?\d+(?:\.\d+)?$/
			&& defined $r->{'longitude'} && $r->{'longitude'} =~ /^-?\d+(?:\.\d+)?$/;
		my ($lat, $lon) = ($r->{'latitude'} + 0, $r->{'longitude'} + 0);
		$fixes++;
		if ($prev) {
			my $dt = ($r->{'timestamp'} - $prev->{'timestamp'}) / 1000;
			my $km = &Manager::help_distance_km($prev->{'lat'}, $prev->{'lon'}, $lat, $lon);
			$total += $km if $dt > 0 && $dt <= $max_gap && (($km / $dt) * 3600) <= $max_speed;
		}
		$prev = { lat => $lat, lon => $lon, timestamp => $r->{'timestamp'} };
	}
	return ($total, $fixes);
}

# ---------------------------------------------------------------- leaving home

# "when did I last leave the house" / "when did I last leave home": the newest
# inside-to-outside crossing of the home plate in the last thirty days. No home
# plate, no fixes, or fixes that never show an inside read as no answer.
sub _travel_leave_answer($low, $now) {
	# "left" is the same departure as "leave" ("when was the last time I left
	# home"); the when-plus-home rule below is unchanged, so a bare "when did I
	# last see ..." has no home word and stays with the history resolver.
	return undef unless $low =~ /\bwhen\b/
		&& ($low =~ /\bleav(?:e|es|ing|t)\b/ || $low =~ /\bleft\b/)
		&& $low =~ /\b(?:home|house)\b/;
	my $plate = &_travel_home_plate();
	return undef unless $plate;
	my $rows = eval {
		&subs::db_query(
			"select latitude, longitude, timestamp from continent where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and latitude is not null and latitude != '' order by cast(timestamp as integer) asc",
			$now - 30 * 86400000, $now)->hashes;
	} || [];
	return undef unless @{$rows};
	my ($inside, $left);
	foreach my $r ( @{$rows} ) {
		next unless defined $r->{'latitude'} && $r->{'latitude'} =~ /^-?\d+(?:\.\d+)?$/
			&& defined $r->{'longitude'} && $r->{'longitude'} =~ /^-?\d+(?:\.\d+)?$/;
		my $here = &_travel_in_plate($plate, $r->{'latitude'} + 0, $r->{'longitude'} + 0);
		$left = $r->{'timestamp'} if defined $inside && $inside && !$here;
		$inside = $here;
	}
	return undef unless defined $left;
	my $when = eval { &subs::_voice_funnel_when($left) } || '';
	return undef unless length $when;
	return {
		handled => 1, kind => 'travel', mode => 'leave', timestamp => $left,
		speech => 'You last left home on ' . $when . '.',
	};
}

# Whether a fix is on the home plate's ground. The plate's own containment
# rule is the answer; a plate with only a reach and no areas falls back to the
# distance the map draws.
sub _travel_in_plate($plate, $lat, $lon) {
	return 0 unless ref $plate eq 'HASH';
	return 1 if eval { &subs::plate_contains($plate, $lat, $lon) };
	my $reach = eval { &subs::plate_reach_km($plate) } || 0;
	return 0 unless $reach > 0;
	my $km = eval { &subs::plate_distance_km($plate, $lat, $lon) };
	return 0 unless defined $km;
	return $km <= $reach ? 1 : 0;
}

# The house's own plate. The weather home plate is the same ground: app 'home',
# with 'me' and 'house' as the spellings older rows used.
sub _travel_home_plate() {
	my $row = eval {
		&subs::db_query(
			"select app, value from settings where setting = 'home_plate' and app in ('home','house','me') and value is not null and value != '' order by case app when 'home' then 0 when 'me' then 1 else 2 end, cast(server_time as integer) desc limit 1"
		)->hashes->[0];
	};
	return undef unless $row && defined $row->{'value'} && length $row->{'value'};
	my $plate = eval { decode_json($row->{'value'}) };
	return (ref $plate eq 'HASH' && %{$plate}) ? $plate : undef;
}

# ---------------------------------------------------------------- nearest place

# "what's the nearest place I've measured" / "what is the closest place you
# know": the nearest home plate to the current fix, with any distance. The
# current fix comes from the same reader "where am I" uses.
sub _travel_nearest_answer($low, $device, $now) {
	return undef unless $low =~ /\b(?:nearest|closest)\b/ && $low =~ /\bplace\b/;
	return undef if $low =~ /\bfrom\b/;
	my $here = eval { &Manager::help_where($now) } || {};
	return undef unless ref $here eq 'HASH' && $here->{'found'}
		&& defined $here->{'latitude'} && defined $here->{'longitude'};
	my $best = &_travel_nearest_plate($here->{'latitude'} + 0, $here->{'longitude'} + 0, $device);
	return undef unless $best;
	return {
		handled => 1, kind => 'travel', mode => 'nearest',
		app => $best->{'app'}, place => $best->{'name'}, km => $best->{'km'},
		speech => 'The nearest place you have measured is ' . $best->{'name'}
			. ', about ' . &_travel_distance_words($best->{'km'}) . ' away.',
	};
}

# The closest visible measured place to a point, or undef when there is none.
sub _travel_nearest_plate($lat, $lon, $device) {
	my $rows = eval {
		&subs::db_query(
			"select app, value from settings where setting = 'home_plate' and value like '%latitude%' limit 400")->hashes;
	} || [];
	my ($best, $best_km);
	foreach my $r ( @{$rows} ) {
		my $app = $r->{'app'} // '';
		next unless length $app;
		next unless eval { &Manager::help_app_visible($app, $device) } || 0;
		my $plate = eval { decode_json($r->{'value'}) } || {};
		my $anchor = eval { &subs::plate_anchor($plate) };
		next unless $anchor && defined $anchor->{'lat'} && defined $anchor->{'lon'};
		my $km = &Manager::help_distance_km($lat, $lon, $anchor->{'lat'}, $anchor->{'lon'});
		if (!defined $best_km || $km < $best_km) {
			$best_km = $km;
			$best = {
				app => $app, name => &subs::format_name($app),
				lat => $anchor->{'lat'}, lon => $anchor->{'lon'}, km => $km,
			};
		}
	}
	return $best;
}

# ---------------------------------------------------------------- place to place

# "how far is the River Trail from home" / "how far is it to the White
# Pine Trail". The target is a measured place; the source is home, where the
# person is now, or another measured place. An unknown or ambiguous place, or
# a missing home plate, returns undef so the Guide can ask.
sub _travel_place_distance_answer($low, $device, $now) {
	return undef unless $low =~ /\bhow\s+far\b/ || $low =~ /\bhow\s+many\s+(?:km|kilomet(?:er|re)s?|miles?)\b/;
	return undef if $low =~ /\b(?:drive|drove|driving|driven|walk|walked|walking)\b/;
	my ($target, $source) = ('', '');
	if ($low =~ /\bhow\s+far\s+is\s+it\s+(?:from\s+(.+?)\s+)?to\s+(.+?)\s*[?.!]*$/) {
		($source, $target) = ($1 // '', $2);
	}
	elsif ($low =~ /\bhow\s+far\s+is\s+(.+?)\s+from\s+(.+?)\s*[?.!]*$/) {
		($target, $source) = ($1, $2);
	}
	else {
		return undef;
	}
	$target = &_travel_place_name($target);
	$source = &_travel_place_name($source);
	return undef unless length $target;
	my $to = &_travel_place_anchor($target, $device, $now);
	return undef unless $to;
	my $from = length $source
		? &_travel_place_anchor($source, $device, $now)
		: &_travel_current_anchor($now);
	return undef unless $from;
	my $km = &Manager::help_distance_km($from->{'lat'}, $from->{'lon'}, $to->{'lat'}, $to->{'lon'});
	my $to_name = ($to->{'app'} // '') eq 'home' ? 'Home' : $to->{'name'};
	return {
		handled => 1, kind => 'travel', mode => 'distance', km => $km,
		place => $to->{'name'}, from => $from->{'name'},
		speech => $to_name . ' is about ' . &_travel_distance_words($km)
			. ' from ' . $from->{'name'} . '.',
	};
}

# Where the person is now, or the home plate when there is no current fix.
sub _travel_current_anchor($now) {
	my $here = eval { &Manager::help_where($now) } || {};
	if (ref $here eq 'HASH' && $here->{'found'}
		&& defined $here->{'latitude'} && defined $here->{'longitude'}) {
		return { app => '', name => 'where you are',
			lat => $here->{'latitude'} + 0, lon => $here->{'longitude'} + 0 };
	}
	my $plate = &_travel_home_plate();
	my $anchor = $plate ? eval { &subs::plate_anchor($plate) } : undef;
	return undef unless $anchor && defined $anchor->{'lat'} && defined $anchor->{'lon'};
	return { app => 'home', name => 'home', lat => $anchor->{'lat'}, lon => $anchor->{'lon'} };
}

# A place name to a point: home, here, a measured place (an exact app wins; one
# partial match is enough; two are ambiguous), or a place that exists only as
# tracked fixes. Undef when the name does not resolve to exactly one place.
sub _travel_place_anchor($name, $device, $now) {
	$name = &_travel_place_name($name);
	return undef unless length $name;
	if ($name =~ /^(?:home|house)$/) {
		my $plate = &_travel_home_plate();
		my $anchor = $plate ? eval { &subs::plate_anchor($plate) } : undef;
		return undef unless $anchor && defined $anchor->{'lat'} && defined $anchor->{'lon'};
		return { app => 'home', name => 'home', lat => $anchor->{'lat'}, lon => $anchor->{'lon'} };
	}
	if ($name =~ /^(?:here|me|my location|where i am)$/) {
		return &_travel_current_anchor($now);
	}
	my $rows = eval {
		&subs::db_query(
			"select app, value from settings where setting = 'home_plate' and value like '%latitude%' limit 400")->hashes;
	} || [];
	my @candidates;
	foreach my $r ( @{$rows} ) {
		my $app = $r->{'app'} // '';
		next unless length $app;
		next unless eval { &Manager::help_app_visible($app, $device) } || 0;
		my $plate = eval { decode_json($r->{'value'}) } || {};
		my $anchor = eval { &subs::plate_anchor($plate) };
		next unless $anchor && defined $anchor->{'lat'} && defined $anchor->{'lon'};
		push @candidates, { app => $app, name => &subs::format_name($app),
			lat => $anchor->{'lat'}, lon => $anchor->{'lon'} };
	}
	my $hit = &_travel_pick_place(\@candidates, $name);
	return $hit if $hit;
	# a place that only exists as tracked fixes
	my $like = '%' . join('%', split /\s+/, $name) . '%';
	my $fixes = eval {
		&subs::db_query(
			"select app, latitude, longitude from continent where app like ? and latitude is not null and latitude != '' limit 300",
			$like)->hashes;
	} || [];
	my %sum;
	foreach my $r ( @{$fixes} ) {
		my $app = $r->{'app'} // '';
		next unless length $app;
		next unless eval { &Manager::help_app_visible($app, $device) } || 0;
		next unless defined $r->{'latitude'} && $r->{'latitude'} =~ /^-?\d+(?:\.\d+)?$/
			&& defined $r->{'longitude'} && $r->{'longitude'} =~ /^-?\d+(?:\.\d+)?$/;
		$sum{$app}{'n'}++;
		$sum{$app}{'lat'} += $r->{'latitude'} + 0;
		$sum{$app}{'lon'} += $r->{'longitude'} + 0;
	}
	@candidates = ();
	foreach my $app ( keys %sum ) {
		push @candidates, {
			app => $app, name => &subs::format_name($app),
			lat => $sum{$app}{'lat'} / $sum{$app}{'n'},
			lon => $sum{$app}{'lon'} / $sum{$app}{'n'},
		};
	}
	return &_travel_pick_place(\@candidates, $name);
}

# One place from the candidates the name matched. An exact app name wins; a
# single partial match is read; two candidates are a question for the Guide.
sub _travel_pick_place($candidates, $name) {
	my $key = &_travel_name_key($name);
	return undef unless ref $candidates eq 'ARRAY' && @{$candidates} && length $key;
	my @exact = grep { &_travel_name_key($_->{'app'}) eq $key } @{$candidates};
	return $exact[0] if @exact == 1;
	return undef if @exact > 1;
	my @part = grep {
		my $app = &_travel_name_key($_->{'app'});
		length $app && (index($app, $key) >= 0 || index($key, $app) >= 0);
	} @{$candidates};
	return $part[0] if @part == 1;
	return undef if @part > 1;
	# A spoken name can misspell the place ("river tail" for "River Trail");
	# one clear near match is read and a tie is still a question for the Guide.
	my @near;
	foreach my $cand ( @{$candidates} ) {
		my $s = &guide_name_near_score($name, $cand->{'app'});
		my $sn = &guide_name_near_score($name, $cand->{'name'});
		$s = $sn if $sn > $s;
		push @near, [ $cand, $s ] if $s >= 0.75;
	}
	if (@near) {
		@near = sort { $b->[1] <=> $a->[1] } @near;
		return $near[0][0]
			if scalar @near == 1 || $near[0][1] - $near[1][1] >= 0.05;
	}
	return undef;
}

# A spoken place name: lower case, without a trailing question mark or a
# leading article. Kept separate from the match key so "the trail" and
# "trail" match the same app.
sub _travel_place_name($name) {
	my $n = lc(defined $name ? $name : '');
	$n =~ s/[\x{2018}\x{2019}]/'/g;
	$n =~ s/^\s+|\s+$//g;
	$n =~ s/[?.!,]+$//;
	$n =~ s/^(?:the|a|an)\s+//;
	$n =~ s/\s+$//;
	return $n;
}

# The comparison key for an app name: lower case, with underscores and runs
# of space read as one space, so river_trail and "River Trail" agree.
sub _travel_name_key($name) {
	my $k = lc(defined $name ? $name : '');
	$k =~ s/[\x{2018}\x{2019}]/'/g;
	$k =~ s/[_\s]+/ /g;
	$k =~ s/^\s+|\s+$//g;
	return $k;
}

# A distance in the words a person uses: metres up close, kilometres farther
# out. Manager::help_distance_km hands back kilometres.
sub _travel_distance_words($km) {
	$km = 0 + (defined $km ? $km : 0);
	my $metres = $km * 1000;
	return int($metres / 10 + 0.5) * 10 . ' metres' if $metres < 1000;
	return sprintf('%.1f km', $km);
}

1;
