#!/usr/bin/perl
package subs;

# Device2: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

# A provider that has answered "no credit" is stood down for a while, so the panel
# can hide its paid models and chat can step down to a free one.
our $AI_UNAVAILABLE_FOR;
our %PERIOD_TREND;
our $SPEED_MEASURE_CAP;
# The speed a GPS fix carried, saved where the evaluator's measurements live: an
# entry on the appointment's own measures ({speed => 5.0, ts => ...}), so every
# reading counts in the readings, averages and trends the same way a typed-in
# measure does. The house reads speed in km/h (the fix carries m/s). The app's
# measure table gets a name for it the first time, so it is a measure the house
# knows rather than a stray key. A fix with no speed (the device gave none) is
# left alone.
#
# Volume is the worry on a walk: a fix every few seconds would pile hundreds of
# readings on one appointment. So a reading is kept at most once a gap, and a
# long track keeps its most recent readings, not all of them. Both knobs are here.
our $SPEED_MEASURE_GAP_MS;
our $device;
our $gb;
our %m;

sub device_label {
	my ($sig) = @_;
	return '' unless defined $sig && length $sig;
	my $names = &device_labels();
	return $names->{$sig} || substr($sig, 0, 8);
}

# Which device records an appointment's movement. Two machines carried together
# would each file their own fixes and the appointment's distance would be
# counted twice; one device records and the rest keep their own current place
# and their home plates, they just do not file the appointment's movement.
#
#   my $recorder = &subs::movement_recorder({ app => $app, appt => $uuid, signatorial => $me, timestamp => $t, fix => { latitude => .., longitude => .., timestamp => .. } });
#
# The house setting movement_device answers: a signatorial names that machine,
# 'every' lets them all record (the old way), and 'auto' (the default) takes the
# device that has actually gone somewhere in the last hour, preferring the one
# that has been recording the appointment longest. The answer is 'none' when
# this device should file nothing: a tablet left in the house must not file its
# own drift into a walk the phone is recording, and it cannot wait to be told -
# a peer's fixes can be an hour behind, or never arrive. So with no other mover
# in view this device's own last few places decide, which is a history it keeps
# whatever an activity accepted from it. The machine that is moving owns the
# activity, whichever one it is.
sub movement_recorder {
	my ($p) = @_;
	$p ||= {};
	my $sig = $p->{'signatorial'} || '';
	my $choice = &setting_grabber({ app => '__president', setting => 'movement_device', device => 'all' });
	$choice = 'auto' unless defined $choice && length $choice;
	return &movement_choice({ choice => $choice, signatorial => $sig }) if $choice ne 'auto';
	my $appt = $p->{'appt'} || '';
	return $sig unless length $appt && length $p->{'app'};
	my $now = $p->{'timestamp'} || &rightNow();
	my $rows = &db_query(
		'select latitude, longitude, timestamp, signatorial from continent where app = ? and uuid like ? and cast(timestamp as integer) >= ? order by cast(timestamp as integer)',
		$p->{'app'}, $appt . '-%', $now - 3600000)->hashes;
	return &movement_choice({ choice => 'auto', signatorial => $sig, rows => $rows, now => $now, fix => $p->{'fix'},
		tail => &motion_tail({ signatorial => $sig, since => $now - 900000 }) });
}

# Does this device file the appointment's movement? Every door that writes a fix
# into an activity asks this one question - the record route, the "anyway" route
# and the headless navigator - so a door added later cannot forget the rule. A
# fix that is not this device's to file still updates this machine's own place
# and runs its home plates; only the activity's track is skipped.
#
#   next unless &subs::movement_records_here({ app => $app, appt => $uuid, signatorial => $me, timestamp => $t });
sub movement_records_here {
	my ($p) = @_;
	$p ||= {};
	my $sig = $p->{'signatorial'} || '';
	my $recorder = &movement_recorder($p);
	return ( !length $recorder || $recorder eq $sig ) ? 1 : 0;
}

# How long another device must be quiet before this one may start filing the
# same trip. Shorter than movement_quiet_gap on purpose: the distance reader
# holds the new leg's fixes and only commits them once the carrier has really
# gone, so filing early costs rows, not kilometres - and a dead phone no longer
# leaves the rest of the walk unfiled.
sub movement_start_gap {
	my ($sig) = @_;
	my $quiet = &movement_quiet_gap();
	my $pace = &navigation_interval($sig);
	my $gap = ( $pace || 600 ) * 1000 * 2;
	return $gap > $quiet ? $quiet : $gap;
}

# The places this device has just been: its current place and the few it held
# before. Only a fix this machine's own GPS made is archived, so the answer to
# "is it moving?" is the machine's own history rather than a guess from the
# fixes an activity happened to accept - a device held silent by the one-device
# rule has no appointment rows at all.
#
#   my $tail = &subs::motion_tail({ signatorial => $sig, since => $t });
#   # [ { latitude, longitude, timestamp }, ... oldest first ]
sub motion_tail {
	my ($p) = @_;
	$p ||= {};
	my $sig = defined $p->{'signatorial'} ? $p->{'signatorial'} : '';
	return [] unless length $sig;
	my $since = $p->{'since'} || ( &rightNow() - 900000 );
	my $rows = &db_query(
		'select latitude, longitude, timestamp from continent where (type = ? or type = ?) and signatorial = ? and cast(timestamp as integer) >= ? order by cast(timestamp as integer)',
		'temporary', 'archived_temporary', $sig, $since)->hashes || [];
	my @out;
	foreach my $r ( @{$rows} ) {
		next unless defined $r->{'latitude'} && defined $r->{'longitude'}
			&& length $r->{'latitude'} && length $r->{'longitude'};
		push @out, {
			latitude => $r->{'latitude'},
			longitude => $r->{'longitude'},
			timestamp => $r->{'timestamp'},
		};
	}
	return \@out;
}

# Keep the place this device held until a moment ago as a motion sample, then
# drop the oldest beyond $keep. The caller writes its new current place next.
# Only a fix this machine's own GPS made belongs here: archiving a place borrowed
# from a peer, or a home plate someone marked, would give a machine a history of
# movement it never made.
#
#   &subs::navigation_place_archive({ signatorial => $sig });
#   &subs::db_insert('continent', $treturner);
sub navigation_place_archive {
	my ($p) = @_;
	$p ||= {};
	my $sig = $p->{'signatorial'} || &signatorial_designer();
	my $keep = defined $p->{'keep'} ? ( 0 + $p->{'keep'} ) : 20;
	my $now = &rightNow();
	&db_update('continent', {
		type => 'archived_temporary',
		server_time => $now,
		warranty => &ago_calc('-1d', $now),
	}, { type => 'temporary', signatorial => $sig });
	# The newest few are enough to tell a walk from a parked device's creep. A cap
	# keeps a machine left running all day from growing the table. A peer drops its
	# copy of these the same way it drops the stale current place, when it resets
	# the machine's place on a reconnect, so no tombstone is written per fix.
	my $old = &db_query(
		'select uuid from continent where type = ? and signatorial = ? order by cast(timestamp as integer) desc',
		'archived_temporary', $sig)->hashes || [];
	my @drop = @{$old};
	splice(@drop, 0, $keep) if scalar @drop > $keep;
	foreach my $row ( @drop ) {
		next unless defined $row->{'uuid'} && length $row->{'uuid'};
		&db_delete('continent', { uuid => $row->{'uuid'} });
	}
}

# The decision behind movement_recorder with the rows already read, so it can be
# tested without a database. An explicit choice answers at once; 'auto' reads
# the appointment's fixes from the last hour and asks two questions in order:
# is another device in view the one that went somewhere, and if not, is this
# device moving - by its own places when the caller hands them in, else by the
# last fix it filed. 'none' says this device files nothing - its own place is a
# different row, and still gets written.
sub movement_choice {
	my ($p) = @_;
	$p ||= {};
	my $sig = $p->{'signatorial'} || '';
	my $choice = $p->{'choice'} || 'auto';
	return $sig if $choice eq 'every' || $choice eq 'all';
	return $choice if $choice ne 'auto';
	my @rows = grep { ref $_ eq 'HASH' } @{ $p->{'rows'} || [] };
	return $sig unless scalar @rows;
	my $now = 0 + ( $p->{'now'} || 0 );
	my (%first, %last, %devs);
	foreach my $r ( @rows ) {
		my $dev = defined $r->{'signatorial'} ? $r->{'signatorial'} : '';
		my $ts = 0 + ( $r->{'timestamp'} || 0 );
		$first{$dev} = $ts if !defined $first{$dev} || $ts < $first{$dev};
		$last{$dev} = $ts if !defined $last{$dev} || $ts > $last{$dev};
		push @{ $devs{$dev} }, $r;
	}
	my (%metres,%pace);
	foreach my $dev ( keys %devs ) {
		my $carrier = &carrier_device( $devs{$dev} );
		$metres{$dev} = $carrier ? $carrier->{'metres'} : 0;
		# The pace is read over the device's own recent fixes, not its whole
		# session: a walk with a long stop in it is judged on the last ten minutes,
		# so a person who sat for a while and then set off is travelling again.
		my @mine = sort { ( $a->{'timestamp'} || 0 ) <=> ( $b->{'timestamp'} || 0 ) } @{ $devs{$dev} };
		my @recent = grep { ( 0 + ( $_->{'timestamp'} || 0 ) ) >= $now - 600000 } @mine;
		@recent = @mine if scalar @recent < 2;
		my $span = ( 0 + $recent[-1]->{'timestamp'} ) - ( 0 + $recent[0]->{'timestamp'} );
		my $recent_carrier = &carrier_device( \@recent );
		my $covered = $recent_carrier ? $recent_carrier->{'metres'} : 0;
		$pace{$dev} = $span > 0 ? $covered / ( $span / 1000 ) : 0; # metres per second
	}
	# A device is travelling only when it has gone somewhere. The jitter floor in
	# carrier_device takes the small shuffles out, but a device parked for hours
	# can still creep a few hundred metres, and the pace is what tells that drift
	# from a walk: a mover keeps walking pace (2 km/h) over its recent fixes. A
	# session too young to judge - one that does not span three minutes yet - is
	# not held to that, so a trip can still start.
	my $furthest = 0;
	foreach my $dev ( keys %metres ) {
		$furthest = $metres{$dev} if ( $metres{$dev} || 0 ) > $furthest;
	}
	my @movers = grep {
		( $metres{$_} || 0 ) >= 100 && ( $metres{$_} || 0 ) >= $furthest * 0.25
			&& ( ( $pace{$_} || 0 ) >= 0.55 || ( ( $last{$_} || 0 ) - ( $first{$_} || 0 ) ) < 180000 )
	} keys %devs;
	my ($win) = sort {
		( $first{$a} || 0 ) <=> ( $first{$b} || 0 )
			|| ( $metres{$b} || 0 ) <=> ( $metres{$a} || 0 )
			|| $a cmp $b
	} @movers;
	if ( defined $win && $win ne $sig ) {
		# another device is the one that went somewhere: this one files nothing
		# while that one is still reporting. A recorder quiet for a start gap has
		# left, and then this device may take the trip over - but only if it has
		# gone somewhere too, which the test below answers. The start gap is
		# shorter than the reader's: the new leg's fixes are held and only joined
		# once the carrier has really gone, so filing a little early costs rows,
		# not kilometres, and the join in the line is short.
		return 'none' unless $now && ( $now - ( $last{$win} || 0 ) ) > &movement_start_gap($sig);
	}
	my $fix = $p->{'fix'};
	# This device's own answer, from its own places when it has them: a machine
	# that has sat in one spot for its last few fixes is not travelling, whatever
	# the activity did or did not accept from it. A phone held silent by the
	# one-device rule has no appointment rows at all, so this is the only place
	# that can still tell it is walking.
	my $tail = $p->{'tail'};
	if ( ref $tail eq 'ARRAY' && scalar @$tail >= 2 ) {
		my $at = ( ref $fix eq 'HASH' && $fix->{'timestamp'} ) ? 0 + $fix->{'timestamp'} : $now;
		my @recent = grep { ( 0 + ( $_->{'timestamp'} || 0 ) ) >= $at - 600000 } @{$tail};
		if ( scalar @recent >= 2 ) {
			my $mine = &carrier_device( \@recent );
			return ( $mine && $mine->{'metres'} >= 100 ) ? $sig : 'none';
		}
	}
	# Without a tail to read: the incoming fix against the last fix this device
	# filed. A telephone in a pocket at home answers its GPS all evening and never
	# leaves the room, so a fix within the jitter of the last one it filed is
	# drift, not travel. The test is a distance, not a pace, so a resumed walk
	# keeps recording: the gap since the last filed fix widens the test, but never
	# past ten minutes' worth, so a stop cannot silence the rest of the trip.
	my ($last_mine) = sort { ( $b->{'timestamp'} || 0 ) <=> ( $a->{'timestamp'} || 0 ) }
		grep { ( defined $_->{'signatorial'} ? $_->{'signatorial'} : '' ) eq $sig } @rows;
	return $sig unless $last_mine;
	return $sig unless ref $fix eq 'HASH';
	my ($lat, $lon) = ( $fix->{'latitude'}, $fix->{'longitude'} );
	return $sig unless defined $lat && defined $lon && length $lat && length $lon;
	my $elapsed = ( 0 + ( $fix->{'timestamp'} || $now ) ) - ( 0 + ( $last_mine->{'timestamp'} || 0 ) );
	return $sig if $elapsed <= 0;
	return $sig unless defined $last_mine->{'latitude'} && defined $last_mine->{'longitude'};
	my $step = &subs::geodesic_offset( $last_mine->{'latitude'}, $last_mine->{'longitude'}, $lat, $lon )->{'metres'};
	my $needed = 50 + 0.2 * ( $elapsed > 600000 ? 600 : $elapsed / 1000 );
	return $step >= $needed ? $sig : 'none';
}

# The places an app went, read from the continent table the GPS fills. A walk's
# track is a run of latitude/longitude rows tied to the appointment; summed here
# into what a report can use: how many places, how far (km), for how long, the
# box they fall in, where it started and ended, and the speed in km/h - from the
# speed the readings carried (the fix gives m/s), or the average worked out from
# the distance and the time when the readings carried no speed of their own.
sub evaluation_continent {
	my ($app, $since) = @_;
	return {} unless $app && $app ne '__president';
	my $rows = &subs::db_query(
		"select latitude, longitude, speed, timestamp from continent where app = ? and latitude is not null and latitude != '' and cast(timestamp as integer) >= ? order by cast(timestamp as integer)",
		$app, ($since || 0));
	return {} unless $rows;
	my ($points, $distance, $first, $last) = (0, 0, undef, undef);
	my ($north, $south, $east, $west);
	my ($sp_sum, $sp_n, $sp_max);
	my ($prev_lat, $prev_lon, $from, $to);
	foreach my $r ( @{ $rows->hashes } ) {
		next unless defined $r->{'latitude'} && $r->{'latitude'} =~ /^-?[0-9]/ && defined $r->{'longitude'} && $r->{'longitude'} =~ /^-?[0-9]/;
		my ($lat, $lon) = ($r->{'latitude'} + 0, $r->{'longitude'} + 0);
		my $ts = 0 + ($r->{'timestamp'} || 0);
		$points++;
		$first = $ts if !defined $first || $ts < $first;
		$last = $ts if !defined $last || $ts > $last;
		$north = $lat if !defined $north || $lat > $north;
		$south = $lat if !defined $south || $lat < $south;
		$east = $lon if !defined $east || $lon > $east;
		$west = $lon if !defined $west || $lon < $west;
		$from ||= [ $lat, $lon ];
		$to = [ $lat, $lon ];
		$distance += &subs::geodesic_offset( $prev_lat, $prev_lon, $lat, $lon )->{'metres'} / 1000 if defined $prev_lat;
		($prev_lat, $prev_lon) = ($lat, $lon);
		if (defined $r->{'speed'} && $r->{'speed'} =~ /^-?[0-9.]+$/) {
			$sp_sum += $r->{'speed'};
			$sp_n++;
			$sp_max = $r->{'speed'} if !defined $sp_max || $r->{'speed'} > $sp_max;
		}
	}
	return {} unless $points;
	my $out = {
		points => $points,
		distance_km => &subs::briefing_number($distance),
		bounds => { north => sprintf('%.4f', $north), south => sprintf('%.4f', $south), east => sprintf('%.4f', $east), west => sprintf('%.4f', $west) },
		from => { latitude => sprintf('%.4f', $from->[0]), longitude => sprintf('%.4f', $from->[1]) },
		to => { latitude => sprintf('%.4f', $to->[0]), longitude => sprintf('%.4f', $to->[1]) },
	};
	if ($last && $first && $last > $first) {
		$out->{'duration_minutes'} = &subs::briefing_number(($last - $first) / 60000);
	}
	if ($sp_n) {
		# the fix carries m/s; the house reads km/h
		$out->{'speed'} = { readings => $sp_n, average => &subs::briefing_number(($sp_sum / $sp_n) * 3.6), max => &subs::briefing_number($sp_max * 3.6), unit => 'km/h' };
	}
	elsif ($last && $first && $last > $first) {
		my $hours = ($last - $first) / 3600000;
		$out->{'speed'} = { average => &subs::briefing_number($distance / $hours), unit => 'km/h' } if $hours > 0;
	}
	return $out;
}

sub continent_speed_measure {
	my ($app, $uuid, $speed, $timestamp) = @_;
	return unless $app && $app ne '' && $uuid;
	return unless defined $speed && $speed =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	my $row = &subs::db_select('appointments', undef, { uuid => $uuid, app => $app })->hashes->[0];
	return unless $row->{'uuid'};
	my $measures = eval { return decode_json $row->{'measures'} } || [];
	my $when = defined $timestamp ? $timestamp : &subs::rightNow();
	# the throttle: the last reading wins a gap, and an out-of-order fix is skipped
	my $last;
	foreach my $entry ( @{$measures} ) {
		next unless defined $entry->{'speed'} && defined $entry->{'ts'};
		$last = $entry->{'ts'} if !defined $last || $entry->{'ts'} > $last;
	}
	return if defined $last && ($when - $last) < $SPEED_MEASURE_GAP_MS;
	push @{$measures}, { speed => sprintf('%.2f', $speed * 3.6), ts => $when };
	# the cap: drop the oldest speed readings once there are too many
	my @speed_idx = grep { defined $measures->[$_]->{'speed'} } 0 .. $#{$measures};
	if (scalar @speed_idx > $SPEED_MEASURE_CAP) {
		my %drop;
		$drop{$_} = 1 for @speed_idx[0 .. (scalar(@speed_idx) - $SPEED_MEASURE_CAP - 1)];
		$measures = [ map { $drop{$_} ? () : $measures->[$_] } 0 .. $#{$measures} ];
	}
	&subs::db_update('appointments', { measures => encode_json($measures), server_time => &subs::rightNow() }, { uuid => $uuid, app => $app });
	my $defs = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || {};
	unless (ref $defs eq 'HASH' && $defs->{'speed'}) {
		$defs->{'speed'} = { type => 'number', unit => 'km/h' };
		&subs::setting_setter({ app => $app, setting => 'app_measures', value => encode_json $defs });
	}
	return 1;
}

# Where the moment sits in the calendar period it is in: the start, the start of
# the next period, and the fraction between them (0 at the opening instant, 1 as
# the next period begins). The periods come off the calendar - a month is however
# many days it holds, and daylight saving is honoured - the same way father_time
# builds a locked window, so a pace read here and a window drawn there agree.
# $week_start is the weekday a week begins on (0 Sunday, 1 Monday): the budget's
# locked window and the trend buckets start their weeks on different days, so
# each caller says which. This is what lets a part-run period be read as a pace
# rather than a fall.
sub period_bounds {
	my ($unit, $now, $week_start) = @_;
	$now = &rightNow() unless defined $now;
	$week_start = 0 unless defined $week_start;
	# Every boundary here is on the person's calendar, not the box's. The house
	# keeps its operating-system clock on UTC on purpose, so a bare localtime
	# would start the day at midnight UTC. Adopt the configured house zone (the
	# same one the clock, the reports and the Guide's prompt read) for the
	# calculation, and put the worker's zone back afterwards.
	my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my $at = localtime($now / 1000);
	# The minute/hour windows come off the instant, not timelocal(): the local
	# minute and second are the same in both occurrences of the hour the clocks
	# repeat at fall-back, and timelocal() always resolves to the first one. This
	# gives each occurrence its own window and keeps a half-hour zone's :30 start.
	my $base = int($now);
	my $start = sub {
		my $offset = shift;
		if ($unit eq 'minute') {
			return $base - ($at->sec * 1000 + $base % 1000) + $offset * 60000;
		}
		if ($unit eq 'hour') {
			return $base - (($at->min * 60 + $at->sec) * 1000 + $base % 1000) + $offset * 3600000;
		}
		if ($unit eq 'year') {
			return timelocal(0, 0, 0, 1, 0, $at->year + $offset) * 1000;
		}
		if ($unit eq 'month') {
			my $index = $at->year * 12 + ($at->mon - 1) + $offset;
			return timelocal(0, 0, 0, 1, $index % 12, int($index / 12)) * 1000;
		}
		if ($unit eq 'week') {
			my $back = ($at->strftime('%w') - $week_start + 7) % 7;
			my $opens = timegm(0, 0, 0, $at->mday, $at->mon - 1, $at->year) - $back * 86400;
			my @date = gmtime($opens + 7 * $offset * 86400);
			return timelocal(0, 0, 0, $date[3], $date[4], $date[5]) * 1000;
		}
		my @date = gmtime(timegm(0, 0, 0, $at->mday, $at->mon - 1, $at->year) + $offset * 86400);
		return timelocal(0, 0, 0, $date[3], $date[4], $date[5]) * 1000;
	};
	my $begin = $start->(0);
	my $end = $start->(1);
	my $fraction = ($end > $begin) ? ($now - $begin) / ($end - $begin) : 1;
	$fraction = 0 if $fraction < 0;
	$fraction = 1 if $fraction > 1;
	$restore_zone->() if ref $restore_zone eq 'CODE';
	return ($begin, $end, $fraction);
}

# A period in the person's words to its bounds. The calendar words (day, week,
# month, year) still come from period_bounds, so "this week" is the calendar
# week; a count ("6 months", "90 days", "last 3 weeks") is a span ending now.
# Returns start, end, a label that reads in a sentence ("this month", "over the
# last 6 months"), the unit and the count.
sub period_span {
	my ($period, $now) = @_;
	$now = &rightNow() unless defined $now;
	my $p = lc(defined $period ? $period : '');
	$p =~ s/[\x{2018}\x{2019}]/'/g;
	$p =~ s/^\s+|\s+$//g;
	$p =~ s/\s+/ /g;
	$p =~ s/^the\s+//;
	$p =~ s/^(?:last|past|previous|trailing)\s+//;
	if ($p =~ /^(\d+)\s*(minute|hour|day|week|month|year)s?$/) {
		my ($n, $unit) = (0 + $1, $2);
		my $ms = { minute => 60000, hour => 3600000, day => 86400000,
			week => 7 * 86400000, month => 30 * 86400000, year => 365 * 86400000 }->{$unit};
		my $label = 'over the last ' . $n . ' ' . $unit . ($n == 1 ? '' : 's');
		return ($now - $n * $ms, $now, $label, $unit, $n);
	}
	my $unit = $p =~ /^(minute|hour|day|week|month|year)$/ ? $p : 'month';
	my ($from, $to) = &period_bounds($unit, $now);
	my $label = { minute => 'this minute', hour => 'this hour', day => 'today',
		week => 'this week', month => 'this month', year => 'this year' }->{$unit};
	return ($from, $to, $label, $unit, 1);
}

# the label of each of the last $n periods of a scope, oldest first, in the same
# form the SQL bucket produces
sub period_trend_labels {
	my ($unit, $n, $now) = @_;
	my @labels;
	if ($unit eq 'minute') {
		for (my $i = $n - 1; $i >= 0; $i--) {
			my @lt = localtime(($now - $i * 60000) / 1000);
			push @labels, sprintf('%04d-%02d-%02dT%02d:%02d', $lt[5] + 1900, $lt[4] + 1, $lt[3], $lt[2], $lt[1]);
		}
	}
	elsif ($unit eq 'hour') {
		for (my $i = $n - 1; $i >= 0; $i--) {
			my @lt = localtime(($now - $i * 3600000) / 1000);
			push @labels, sprintf('%04d-%02d-%02dT%02d', $lt[5] + 1900, $lt[4] + 1, $lt[3], $lt[2]);
		}
	}
	elsif ($unit eq 'day') {
		for (my $i = $n - 1; $i >= 0; $i--) {
			my @lt = localtime(($now - $i * 86400000) / 1000);
			push @labels, sprintf('%04d-%02d-%02d', $lt[5] + 1900, $lt[4] + 1, $lt[3]);
		}
	}
	elsif ($unit eq 'week') {
		my $dow = (localtime($now / 1000))[6];
		my $monday = $now - (($dow + 6) % 7) * 86400000;
		for (my $i = $n - 1; $i >= 0; $i--) {
			my @m = localtime(($monday - $i * 7 * 86400000) / 1000);
			push @labels, sprintf('%04d-%02d-%02d', $m[5] + 1900, $m[4] + 1, $m[3]);
		}
	}
	elsif ($unit eq 'month') {
		my @lt = localtime($now / 1000);
		my ($y, $mo) = ($lt[5] + 1900, $lt[4]);
		my @rev;
		for (my $i = 0; $i < $n; $i++) {
			my $mm = $mo - $i;
			my $yy = $y;
			while ($mm < 0) { $mm += 12; $yy--; }
			push @rev, sprintf('%04d-%02d', $yy, $mm + 1);
		}
		@labels = reverse @rev;
	}
	elsif ($unit eq 'year') {
		my $y = (localtime($now / 1000))[5] + 1900;
		for (my $i = $n - 1; $i >= 0; $i--) { push @labels, sprintf('%04d', $y - $i); }
	}
	return @labels;
}

# The last few periods of every scope, oldest first, as "label=count ..." - the
# same compact shape as a window's daily_counts, but for month, week, day, hour
# and minute as well, so the model reads the pace period by period. $count is the
# app's own scope count (how many periods its graph walks), capped per scope so
# the short clocks do not swamp the prompt.
sub evaluation_period_trends {
	my ($app, $count) = @_;
	return {} unless $app && $app ne '__president';
	$count = 30 unless $count && $count =~ /^[0-9]+$/ && $count > 0;
	my $now = &subs::rightNow();
	my $out = {};
	foreach my $unit ( qw/minute hour day week month year/ ) {
		my $spec = $PERIOD_TREND{$unit};
		my $n = $count < $spec->{'cap'} ? $count : $spec->{'cap'};
		my @labels = &subs::period_trend_labels($unit, $n, $now);
		next unless scalar @labels;
		# a period ahead of the oldest label can still start within a week/month
		# of it, so the scan reaches back one period further than the labels
		my $since = $now - ($n + 1) * $spec->{'seconds'} * 1000;
		my $rows = &subs::db_query(
			'select ' . $spec->{'bucket'} . ' as bucket, count(*) as c from appointments where app = ? and cast(timestamp as integer) >= ? group by bucket',
			$app, $since)->hashes;
		my %c = map { $_->{'bucket'} => ($_->{'c'} + 0) } @{$rows};
		# a scope with nothing at all in its window says nothing a trend can use - an
		# hourly app is quiet across the last thirty minutes by design - so it is left
		# out rather than handed over as a row of zeros the model might remark on
		next unless grep { $c{$_} } @labels;
		# the newest period is the one still running, so its count is a part of a
		# period, not a whole one. It is handed over as label=count/percent, the
		# percent saying how far through that period the run happened, so a low count
		# early in the period reads as a period in progress rather than a pace falling
		# away. The label buckets start their weeks on Monday, so the fraction is read
		# from the same Monday.
		my $newest = $labels[-1];
		my (undef, undef, $elapsed) = &period_bounds($unit, $now, 1);
		my $percent = int($elapsed * 100 + 0.5);
		$out->{$unit} = join ' ', map {
			$_ eq $newest ? $_ . '=' . ($c{$_} || 0) . '/' . $percent . '%' : $_ . '=' . ($c{$_} || 0)
		} @labels;
	}
	return $out;
}

# every day of the window, so a lag stays a lag in calendar days even when a
# series has holes in it
sub evaluation_window_days {
	my ($since) = @_;
	my $now = &subs::rightNow();
	my @days;
	for (my $t = $since; $t <= $now + 86400000; $t += 86400000) {
		my @lt = localtime($t / 1000);
		push @days, sprintf('%04d-%02d-%02d', $lt[5] + 1900, $lt[4] + 1, $lt[3]);
	}
	my %seen;
	return [ grep { !$seen{$_}++ } @days ];
}

# Pearson over day maps that may have holes - a day without a reading is not a
# zero reading - joined on the window's days, so the best lag is in days
sub day_map_correlation {
	my ($da, $db, $days) = @_;
	my $n = scalar @{$days};
	my ($best, $best_lag);
	foreach my $lag ( -2 .. 2 ) {
		my ($sx,$sy,$sxx,$syy,$sxy,$m) = (0,0,0,0,0,0);
		foreach my $i ( 0 .. $n - 1 ) {
			my $j = $i + $lag;
			next if $j < 0 || $j > $n - 1;
			my $xa = $da->{ $days->[$i] };
			my $yb = $db->{ $days->[$j] };
			next unless defined $xa && defined $yb;
			$sx += $xa; $sy += $yb; $sxx += $xa ** 2; $syy += $yb ** 2; $sxy += $xa * $yb; $m++;
		}
		next if $m < 14;
		my $den = sqrt(($m * $sxx - $sx ** 2) * ($m * $syy - $sy ** 2));
		next unless $den;
		my $r = ($m * $sxy - $sx * $sy) / $den;
		if (!defined $best || abs($r) > abs($best)) { $best = $r; $best_lag = $lag; }
	}
	return undef unless defined $best;
	return { r => sprintf('%.2f', $best), lag_days => $best_lag };
}

# Two series that both run on nearly every day of the window correlate by
# construction - the calendar, not a cause. The maps that can have holes
# (measured readings) count a day by being defined, the others by being non-zero.
sub daily_habit {
	my ($da, $db, $days, $da_holes, $db_holes) = @_;
	my $n = scalar @{$days};
	return 0 unless $n;
	my $a = $da_holes ? (grep { defined $da->{$_} } @{$days}) : (grep { ($da->{$_} || 0) != 0 } @{$days});
	my $b = $db_holes ? (grep { defined $db->{$_} } @{$days}) : (grep { ($db->{$_} || 0) != 0 } @{$days});
	return 0 unless $a >= 0.8 * $n && $b >= 0.8 * $n;
	return 1;
}

# what else was happening: every app's daily counts and every numeric measure
# any app logged, correlated against the targets. The relational window only
# knows the apps it was shown, so a headache never gets to blame the humidity
# unless it is asked to look at the whole house.
sub context_correlations {
	my ($targets, $days, $counts, $measures) = @_;
	my @candidates;
	foreach my $capp ( sort keys %{$counts} ) {
		push @candidates, { app => $capp, measure => undef, day_map => $counts->{$capp} };
	}
	foreach my $capp ( sort keys %{$measures} ) {
		foreach my $name ( sort keys %{$measures->{$capp}} ) {
			push @candidates, { app => $capp, measure => $name, day_map => $measures->{$capp}->{$name} };
		}
	}
	# a source that shows up on nearly every day is a schedule, not a signal: a
	# metal price, a weather reading or a currency quote fetched every day
	# correlates with everything by construction. Its presence is filtered out
	# before it can be offered as a finding; a reading that actually comes and
	# goes (fewer days, real movement) still gets its chance.
	my $n_days = scalar @{$days};
	foreach my $cand ( @candidates ) {
		my $holes = defined $cand->{'measure'};
		my $present = $holes ? (grep { defined $cand->{'day_map'}->{$_} } @{$days}) : (grep { ($cand->{'day_map'}->{$_} || 0) != 0 } @{$days});
		$cand->{'presence'} = $n_days ? $present / $n_days : 1;
	}
	my @out;
	foreach my $target ( @{$targets} ) {
		my $tseries = $target->{'measure'} ? ($measures->{ $target->{'app'} }->{ $target->{'measure'} } || {}) : ($counts->{ $target->{'app'} } || {});
		next unless scalar keys %{$tseries};
		my @tx = $target->{'measure'} ? () : map { $tseries->{$_} || 0 } @{$days};
		# a target that barely ran cannot carry a count correlation - the pair
		# would be the target's one day wearing the candidate's habits. Sparse
		# days are the different list's business instead.
		my $target_active = grep { ($tseries->{$_} || 0) > 0 } @{$days};
		foreach my $cand ( @candidates ) {
			# a series is not a story against itself
			next if $cand->{'app'} eq $target->{'app'} && !defined $cand->{'measure'} && !defined $target->{'measure'};
			next if $cand->{'app'} eq $target->{'app'} && defined $cand->{'measure'} && defined $target->{'measure'} && $cand->{'measure'} eq $target->{'measure'};
			next if $cand->{'presence'} >= 0.8;
			my $c;
			if (!defined $cand->{'measure'} && !defined $target->{'measure'}) {
				my @cx = map { $cand->{'day_map'}->{$_} || 0 } @{$days};
				$c = ($target_active >= 7) ? &subs::series_correlation(\@cx, \@tx) : undef;
			}
			else {
				# a count of nothing on a day is zero, but a missing reading is a hole
				my $cmap = defined $cand->{'measure'} ? $cand->{'day_map'} : { map { $_ => ($cand->{'day_map'}->{$_} || 0) } @{$days} };
				my $tmap = defined $target->{'measure'} ? $tseries : { map { $_ => ($tseries->{$_} || 0) } @{$days} };
				$c = &subs::day_map_correlation($cmap, $tmap, $days);
			}
			next unless $c && abs($c->{'r'}) >= 0.6;
			my $entry = { app => $cand->{'app'}, vs_app => $target->{'app'}, r => $c->{'r'}, lag_days => $c->{'lag_days'} };
			$entry->{'measure'} = $cand->{'measure'} if defined $cand->{'measure'};
			$entry->{'vs_measure'} = $target->{'measure'} if defined $target->{'measure'};
			$entry->{'habit'} = 1 if &subs::daily_habit($cand->{'day_map'}, $tseries, $days, defined $cand->{'measure'}, defined $target->{'measure'});
			push @out, $entry;
		}
	}
	# the arms-length list leads with the pairs that are not just two daily
	# habits; the habits still trail it, flagged, so the report can name them
	@out = sort { ($a->{'habit'} || 0) <=> ($b->{'habit'} || 0) || abs($b->{'r'}) <=> abs($a->{'r'}) } @out;
	splice(@out, 10) if scalar @out > 10;
	return \@out;
}

# What ran around this app's own occurrences: for each occurrence, the other
# apps whose occurrences fall within a window either side of it, so a thing that
# consistently happens at the same time of day - the coffee after waking, the
# walk after lunch, the code right after the coffee - stands out. A correlation
# of daily totals drowns that in the calendar (two daily routines move together
# by construction); an event read asks instead how often the thing was actually
# there when this one happened, against how often chance would put it there.
# Returns the apps that co-occur more than chance, each with how many of this
# app's occurrences had it nearby (hits), how many were scanned (of), the lift
# over chance, and the average offset in minutes (negative when it tends to come
# before this app, positive after).
sub evaluation_context_scan {
	my ($app, $since, $delta, $cap) = @_;
	return [] unless $app && $app ne '__president';
	$since = &subs::rightNow() - 60 * 86400000 unless $since;
	$delta = 30 * 60000 unless $delta && $delta > 0;
	$cap ||= 8;
	my $rows = &subs::db_query('select app, cast(timestamp as integer) as ts from appointments where cast(timestamp as integer) >= ? order by ts', $since)->hashes;
	my @all = map { { ts => $_->{'ts'} + 0, app => $_->{'app'} } } @{$rows};
	return [] unless scalar @all;
	my $span = &subs::rightNow() - $since;
	$span = 1 unless $span > 0;
	my (%total, @targets);
	foreach my $e ( @all ) {
		$total{ $e->{'app'} }++;
		push @targets, $e->{'ts'} if $e->{'app'} eq $app;
	}
	return [] unless scalar @targets >= 3;
	# a sliding window over the sorted events: as the occurrence walks forward,
	# events enter at the far edge and leave at the near one, so one pass counts
	# the co-occurrences and their signed offsets
	my (%hits, %offset, %count, %tsum);
	my ($lo, $hi) = (0, 0);
	my $N = scalar @all;
	foreach my $t ( @targets ) {
		while ($hi < $N && $all[$hi]{'ts'} <= $t + $delta) { my $a = $all[$hi]{'app'}; $count{$a}++; $tsum{$a} += $all[$hi]{'ts'}; $hi++; }
		while ($lo < $hi && $all[$lo]{'ts'} < $t - $delta) { my $a = $all[$lo]{'app'}; $count{$a}--; $tsum{$a} -= $all[$lo]{'ts'}; $lo++; }
		foreach my $y ( keys %count ) {
			next if $y eq $app || !$count{$y};
			$hits{$y} += $count{$y};
			$offset{$y} += $tsum{$y} - $t * $count{$y};
		}
	}
	my $nX = scalar @targets;
	my @out;
	foreach my $y ( keys %hits ) {
		next unless $total{$y};
		my $expect = $nX * $total{$y} * (2 * $delta) / $span;
		next if $expect <= 0;
		my $lift = $hits{$y} / $expect;
		next if $hits{$y} < 4 || $lift < 1.5;
		push @out, {
			app => $y,
			hits => $hits{$y},
			of => $nX,
			lift => sprintf('%.1f', $lift),
			offset_minutes => sprintf('%.0f', $offset{$y} / $hits{$y} / 60000),
		};
	}
	@out = sort { $b->{'lift'} <=> $a->{'lift'} || $b->{'hits'} <=> $a->{'hits'} } @out;
	splice(@out, $cap) if scalar @out > $cap;
	return \@out;
}

# what was out of the ordinary on the days this app ran: every measure's
# average on those days against its average on the window's other days, scaled
# by how spread the measure is. A sparse app can still point at a reading this
# way, which a correlation needs too many days to do.
sub measure_contrasts {
	my ($app, $days, $counts, $measures) = @_;
	my %active = map { $_ => 1 } keys %{ $counts->{$app} || {} };
	my @out;
	foreach my $capp ( sort keys %{$measures} ) {
		foreach my $name ( sort keys %{$measures->{$capp}} ) {
			my (@on, @off);
			foreach my $day ( @{$days} ) {
				my $v = $measures->{$capp}->{$name}->{$day};
				next unless defined $v;
				if ($active{$day}) { push @on, $v; } else { push @off, $v; }
			}
			# one day with the app is the case this list exists for - a single
			# headache against the rest of the month - so only the other side
			# needs some width to it
			next if scalar @on < 1 || scalar @off < 3;
			my ($sum_all, $sum_on, $n_all) = (0, 0, 0);
			foreach my $v ( @on ) { $sum_on += $v; $sum_all += $v; $n_all++; }
			foreach my $v ( @off ) { $sum_all += $v; $n_all++; }
			my $mean_on = $sum_on / scalar @on;
			my $mean_off = ($sum_all - $sum_on) / scalar @off;
			my $mean = $sum_all / $n_all;
			my $var = 0;
			$var += ($_ - $mean) ** 2 foreach ( @on, @off );
			my $sd = sqrt($var / $n_all);
			next unless $sd;
			# a measure that barely moves (a currency quote) turns a cent into a
			# large z: the list is for readings that actually vary
			next unless $sd >= 0.03 * abs($mean);
			my $z = ($mean_on - $mean_off) / $sd;
			next unless abs($z) >= 0.8;
			push @out, {
				app => $capp, measure => $name,
				on_days => &subs::briefing_number($mean_on),
				off_days => &subs::briefing_number($mean_off),
				z => &subs::briefing_number($z),
				days_on => scalar @on, days_off => scalar @off,
			};
		}
	}
	@out = sort { abs($b->{'z'}) <=> abs($a->{'z'}) } @out;
	splice(@out, 8) if scalar @out > 8;
	return \@out;
}

# ---- OpenAI-compatible custom endpoints -----------------------------------
# A person adds an endpoint under Configure -> Plat -> AI as JSON:
#   [ { "name": "my-endpoint", "label": "My Endpoint",
#       "base_url": "https://api.example.com/v1",
#       "models": [ { "name": "...", "display_name": "...",
#                     "max_tokens": 1000000, "max_output_tokens": 32000,
#                     "reasoning_effort": "medium",
#                     "capabilities": { "tools": true, "images": true,
#                       "parallel_tool_calls": true, "prompt_cache_key": true,
#                       "caching": true, "chat_completions": true, "interleaved_reasoning": true,
#                       "max_tokens_parameter": true } } ] } ]
# Each endpoint becomes provider id custom_<name> with its key in the ordinary
# secret setting custom_<name>_key, and each model is addressed as
# custom_<name>:<model> so it lists, routes and filters like every other
# provider. Invalid entries are skipped on read; the save route validates.

sub ai_provider_is_custom {
	my ($id) = @_;
	return (defined $id && !ref $id && $id =~ /^custom_[a-z0-9_]+$/) ? 1 : 0;
}

# Normalise the endpoint setting. With $strict true a malformed entry is an
# error the save route can show; on read it is skipped so one bad row cannot
# take the whole panel down.
sub ai_custom_endpoints_clean {
	my ($raw, $strict) = @_;
	my $fail = sub {
		my ($msg) = @_;
		return { ok => 0, error => $msg } if $strict;
		return { ok => 1, endpoints => [], keys => {} };
	};
	my $doc = $raw;
	if (defined $raw && !ref $raw && length "$raw") {
		my $text = "$raw";
		$text = encode_utf8($text) if utf8::is_utf8($text);
		$doc = eval { decode_json($text) };
		return $fail->('the endpoint list is not valid JSON') if $@ || !defined $doc;
	}
	return $fail->('the endpoint list is not valid JSON') unless defined $doc && (ref $doc eq 'ARRAY' || ref $doc eq 'HASH');
	my @entries = ref $doc eq 'ARRAY' ? @{$doc}
		: (ref $doc->{'endpoints'} eq 'ARRAY' ? @{ $doc->{'endpoints'} } : ($doc));
	my (@out, %keys, %seen);
	foreach my $entry ( @entries ) {
		next unless ref $entry eq 'HASH';
		my $name = defined $entry->{'name'} ? $entry->{'name'} : ($entry->{'id'} // '');
		$name = '' if ref $name;
		$name = "$name";
		$name =~ s/^\s+|\s+$//g;
		$name =~ s/^custom_//i;
		my $slug = lc $name;
		$slug =~ s/[^a-z0-9]+/_/g;
		$slug =~ s/^_+|_+$//g;
		$slug =~ s/_+/_/g;
		if (!length $slug) {
			return $fail->('every endpoint needs a name') if $strict;
			next;
		}
		if ($seen{$slug}++) {
			return $fail->('the endpoint name ' . $slug . ' is used twice') if $strict;
			next;
		}
		my $label = defined $entry->{'label'} ? $entry->{'label'} : ($entry->{'display_name'} // $name);
		$label = '' if ref $label;
		$label = "$label";
		$label =~ s/^\s+|\s+$//g;
		$label = $slug unless length $label;
		my $base = defined $entry->{'base_url'} ? $entry->{'base_url'} : ($entry->{'url'} // '');
		$base = '' if ref $base;
		$base = "$base";
		$base =~ s/^\s+|\s+$//g;
		$base =~ s/\/+$//;
		unless ($base =~ m{^https?://[^\s/]+}i) {
			return $fail->('the endpoint ' . $slug . ' needs a base_url beginning with http:// or https://') if $strict;
			next;
		}
		my @models_raw = ref $entry->{'models'} eq 'ARRAY' ? @{ $entry->{'models'} } : ();
		my (@models, %model_seen);
		foreach my $m ( @models_raw ) {
			my $spec;
			if (!ref $m) {
				$m = "$m";
				$m =~ s/^\s+|\s+$//g;
				next unless length $m;
				$spec = { name => $m, display_name => $m };
			}
			elsif (ref $m eq 'HASH') {
				my $nm = defined $m->{'name'} ? $m->{'name'} : ($m->{'id'} // ($m->{'model'} // ''));
				$nm = '' if ref $nm;
				$nm = "$nm";
				$nm =~ s/^\s+|\s+$//g;
				if (!length $nm) {
					return $fail->('every model of ' . $slug . ' needs a name') if $strict;
					next;
				}
				my $display = (defined $m->{'display_name'} && !ref $m->{'display_name'} && length $m->{'display_name'})
					? "$m->{'display_name'}" : $nm;
				$display =~ s/^\s+|\s+$//g;
				$spec = { name => $nm, display_name => $display };
				foreach my $num (qw/max_tokens max_output_tokens/) {
					my $v = $m->{$num};
					$spec->{$num} = int($v + 0) if defined $v && !ref $v && "$v" =~ /^\d+$/ && $v > 0;
				}
				if (defined $m->{'reasoning_effort'} && !ref $m->{'reasoning_effort'}) {
					my $eff = "$m->{'reasoning_effort'}";
					$eff =~ s/^\s+|\s+$//g;
					$spec->{'reasoning_effort'} = $eff if length $eff;
				}
				my %caps;
				if (ref $m->{'capabilities'} eq 'HASH') {
					foreach my $k ( keys %{ $m->{'capabilities'} } ) {
						my $v = $m->{'capabilities'}{$k};
						next if ref $v && !JSON::PP::is_bool($v);
						$caps{$k} = ref $v ? ($v ? 1 : 0)
							: (($v && "$v" !~ /^(?:0|false|off|no)$/i) ? 1 : 0);
					}
				}
				$spec->{'capabilities'} = \%caps if %caps;
			}
			next unless $spec;
			if ($model_seen{ $spec->{'name'} }++) {
				return $fail->('the model ' . $spec->{'name'} . ' is listed twice for ' . $slug) if $strict;
				next;
			}
			push @models, $spec;
		}
		unless (@models) {
			return $fail->('the endpoint ' . $slug . ' needs at least one model') if $strict;
			next;
		}
		my $id = 'custom_' . $slug;
		my $api_key = defined $entry->{'api_key'} ? $entry->{'api_key'} : $entry->{'key'};
		$api_key = undef if defined $api_key && ref $api_key;
		$keys{$id . '_key'} = "$api_key" if defined $api_key && length "$api_key";
		push @out, {
			id => $id,
			name => $slug,
			label => $label,
			base_url => $base,
			key_setting => $id . '_key',
			models => \@models,
		};
	}
	if ($strict && !@out) {
		return $fail->('add at least one endpoint with a name, a base_url and a model');
	}
	return { ok => 1, endpoints => \@out, keys => \%keys };
}

# The configured endpoints, normalised (lenient on read).
sub ai_custom_endpoints {
	my $read = sub {
		my ($device) = @_;
		my %opts;
		if ($_subs_provides->('setting_grabber')) {
			%opts = ( app => 'mail', setting => 'ai_custom_endpoints' );
			$opts{'device'} = $device if defined $device && length $device;
			return eval { &subs::setting_grabber(\%opts) };
		}
		%opts = ( app => 'mail', settings => ['ai_custom_endpoints'] );
		$opts{'device'} = $device if defined $device && length $device;
		my $values = eval { &subs::settings_grabber(\%opts) };
		return ref $values eq 'HASH' ? $values->{'ai_custom_endpoints'} : undef;
	};
	# The house row wins once written; a legacy per-device row is the fallback
	# until the next save moves the list onto the `all` row.
	my $raw = $read->('all');
	if (!defined $raw || (!ref $raw && !length "$raw")) {
		$raw = $read->();
	}
	my $clean = &ai_custom_endpoints_clean($raw, 0);
	return ref $clean->{'endpoints'} eq 'ARRAY' ? $clean->{'endpoints'} : [];
}

# One custom model, with its endpoint and capabilities, or undef.
sub ai_custom_model_spec {
	my ($model) = @_;
	return undef unless defined $model && !ref $model && length $model;
	my ($provider, $name) = $model =~ /^([a-z][a-z0-9_]*):(.+)$/;
	return undef unless defined $provider && &ai_provider_is_custom($provider) && defined $name && length $name;
	my ($ep) = grep { ($_->{'id'} || '') eq $provider } @{ &ai_custom_endpoints() };
	return undef unless $ep;
	my ($m) = grep { ($_->{'name'} || '') eq $name } @{ $ep->{'models'} || [] };
	return undef unless $m;
	return { %$m, provider => $provider, endpoint => $ep };
}

# The URL for one endpoint path. A base ending in /chat/completions (or the
# audio path being asked for) is used as given; a bare host gets /v1; anything
# else appends the path.
sub ai_custom_endpoint_url {
	my ($base, $path) = @_;
	return '' unless defined $base && !ref $base && length $base;
	$base =~ s/^\s+|\s+$//g;
	$base =~ s/\/+$//;
	$path = '' unless defined $path && !ref $path;
	$path =~ s/^\/+//;
	$path = 'chat/completions' unless length $path;
	return $base if $base =~ m{/\Q$path\E$}i;
	return $base . '/v1/' . $path if $base =~ m{^https?://[^/]+$}i;
	return $base . '/' . $path;
}

# Capabilities for a custom model: the name guess supplies the base and the
# capability flags override it, so images => true adds vision and false removes
# it. Optional names let an endpoint serve the other roles too.
sub _ai_custom_model_caps {
	my ($spec, $name) = @_;
	$name = (ref $spec eq 'HASH' && defined $spec->{'name'} && length $spec->{'name'}) ? $spec->{'name'}
		: (defined $name ? $name : '');
	my @caps = &ai_model_caps_by_name($name);
	my $c = (ref $spec eq 'HASH' && ref $spec->{'capabilities'} eq 'HASH') ? $spec->{'capabilities'} : {};
	my $set = sub {
		my ($cap, $on) = @_;
		@caps = grep { $_ ne $cap } @caps;
		push @caps, $cap if $on;
	};
	$set->('chat', $c->{'chat_completions'} ? 1 : 0) if exists $c->{'chat_completions'};
	$set->('vision', $c->{'images'} ? 1 : 0) if exists $c->{'images'};
	if (exists $c->{'audio'} || exists $c->{'transcription'}) {
		$set->('audio', ($c->{'audio'} || $c->{'transcription'}) ? 1 : 0);
	}
	if (exists $c->{'image_generation'} || exists $c->{'image'}) {
		$set->('image', ($c->{'image_generation'} || $c->{'image'}) ? 1 : 0);
	}
	if (exists $c->{'image_editing'} || exists $c->{'image_edit'}) {
		$set->('image-edit', ($c->{'image_editing'} || $c->{'image_edit'}) ? 1 : 0);
	}
	if (exists $c->{'audio_generation'} || exists $c->{'audio_gen'} || exists $c->{'tts'}) {
		$set->('audio-gen', ($c->{'audio_generation'} || $c->{'audio_gen'} || $c->{'tts'}) ? 1 : 0);
	}
	if (exists $c->{'video_generation'} || exists $c->{'video_gen'}) {
		$set->('video-gen', ($c->{'video_generation'} || $c->{'video_gen'}) ? 1 : 0);
	}
	if (exists $c->{'nsfw'} || exists $c->{'adult'} || exists $c->{'uncensored'}) {
		$set->('nsfw', ($c->{'nsfw'} || $c->{'adult'} || $c->{'uncensored'}) ? 1 : 0);
	}
	my %seen;
	@caps = grep { !$seen{$_}++ } @caps;
	return @caps;
}

# Every AI provider the Platform panel can point a model at, and the models each
# offers. A model is chosen by id: a bare name goes to the local Ollama,
# @cf/... to Cloudflare, and everything else is "provider:model".
sub ai_providers {
	# OpenCode's free ids cost nothing without a Go plan; they ride in its model
	# list beside the paid ones, and free_models names them so ai_model_paid leaves
	# them offered when the account is out of Go credit. The ids are the gateway's
	# own /models catalogue (https://opencode.ai/inference/v1/models); Ai2's
	# ai_opencode_catalogue refreshes a cached copy of it, so this list is the
	# offline fallback rather than the whole truth.
	my @opencode_free = qw/
		big-pickle mimo-v2.6-flash-free deepseek-v4.1-flash-free
		iceman-free nemotron-3.5-super-vl-free nemotron-3.5-lightning-free
		hy4-flash-free muse-ember-1.1-free seaglass-alpha-free
		subq-savant-1.4-free flint-v1.1-free
	/;
	my @opencode_models = qw/
		claude-fable-5 claude-fable-5-1 claude-fable-5-2
		claude-haiku-4-5 claude-haiku-5-5
		claude-opus-4-5 claude-opus-4-6 claude-opus-4-7 claude-opus-4-8
		claude-opus-5 claude-opus-5-5
		claude-sonnet-4-6 claude-sonnet-5 claude-sonnet-5-5
		deepseek-v4.1-flash deepseek-v4.1-flash-ultra-fast deepseek-v4-pro
		gemini-3.5-flash gemini-3.5-flash-lite gemini-3.6-flash
		gemini-3.7-flash gemini-3.8-flash
		gemini-4-argon gemini-4-carbon gemini-4-hydrogen gemini-4-neon
		glm-5.3 glm-5.3-flash
		gpt-5 gpt-5-codex gpt-5-nano
		gpt-5.1 gpt-5.1-codex gpt-5.1-codex-max gpt-5.1-codex-mini
		gpt-5.2 gpt-5.2-codex gpt-5.3-codex gpt-5.3-codex-spark
		gpt-5.4 gpt-5.4-mini gpt-5.4-nano gpt-5.4-pro
		gpt-5.5 gpt-5.5-pro gpt-5.6-luna gpt-5.6-sol gpt-5.6-terra
		gpt-6-astra gpt-6-sol gpt-6-luna gpt-6.1-sol gpt-6.2-astra gpt-6.2-sol
		grok-4.5 grok-4.6 grok-4.7 grok-build-0.1
		kimi-k3 kimi-k3.1-pro
		minimax-m2.5 minimax-m2.7 minimax-m3
		mistral-large-4
		muse-ember-1.0 muse-spark-1.2 muse-spark-1.3 muse-wonder-1.0
		qwen3.5-plus qwen3.6-plus qwen3.8-flash qwen3.8-max qwen3.8-omni-flash
		amazon-ergo-1.0
	/;
	# Alibaba Token Plan (Personal) serves the OpenAI-compatible text models
	# below at token-plan.ap-southeast-1.maas.aliyuncs.com, reached as
	# alibaba_subscription:<id>. Image, video, audio and decision models are on
	# their own endpoints and are not chat choices. The model ids are the live
	# token-plan /models catalogue; auto picks an underlying model and has no
	# fixed list price.
	my @alibaba_subscription_models = qw/
		auto qwen4-max qwen3.8-max qwen3.8-flash qwen3.7-max qwen3.7-plus qwen3.6-flash
		deepseek-v4.1-flash-1214 deepseek-v4.1-flash-1017 deepseek-v4.1-flash
		deepseek-v4-pro deepseek-v4-pro-0813 deepseek-v4-flash-0731
		glm-5.4 glm-5.3 glm-5.2
	/;
	# Alibaba Token Plan also serves image, video and speech-synthesis models
	# on their own native endpoints (not the chat protocol), so they are carried in the
	# same provider group with explicit capabilities: the Plat AI role pickers offer
	# them only where they apply, and Marker's image-editing picker gets the edit-capable
	# image models. qwen-image-3.0-pro generates and edits; wan2.7-image and
	# wan2.7-image-pro generate; qwen-audio-3.0-tts-plus speaks; the video family is
	# one async job per call. The two qwen-image-2.x ids are Team Edition only and are
	# named here so a Team house sees them, while a Personal key simply refuses them.
	my @alibaba_subscription_media_models = qw/
		qwen-image-3.0-pro qwen-image-2.0-pro qwen-image-2.0
		wan2.7-image wan2.7-image-pro
		qwen-audio-3.0-tts-plus
		wan3.0-video happyhorse-1.1-t2v happyhorse-1.1-i2v happyhorse-1.1-r2v happywan
	/;
	my %alibaba_subscription_media_specs = (
		'qwen-image-3.0-pro'    => { capabilities => { chat_completions => 0, image_generation => 1, image_editing => 1 } },
		'qwen-image-2.0-pro'    => { capabilities => { chat_completions => 0, image_generation => 1 } },
		'qwen-image-2.0'        => { capabilities => { chat_completions => 0, image_generation => 1 } },
		'wan2.7-image'          => { capabilities => { chat_completions => 0, image_generation => 1 } },
		'wan2.7-image-pro'      => { capabilities => { chat_completions => 0, image_generation => 1 } },
		'qwen-audio-3.0-tts-plus' => { capabilities => { chat_completions => 0, audio_generation => 1 } },
		'wan3.0-video'          => { capabilities => { chat_completions => 0, video_generation => 1 } },
		'happyhorse-1.1-t2v'    => { capabilities => { chat_completions => 0, video_generation => 1 } },
		'happyhorse-1.1-i2v'    => { capabilities => { chat_completions => 0, video_generation => 1 } },
		'happyhorse-1.1-r2v'    => { capabilities => { chat_completions => 0, video_generation => 1 } },
		'happywan'              => { capabilities => { chat_completions => 0, video_generation => 1 } },
	);
	# Model Studio's published Singapore list price, USD per million input and
	# output tokens. Ai3 converts them to Token Plan Credits and plan dollars
	# (see ai_subscription_plan): the plan meters a model at 400 Credits per US$1
	# of list price, so a Pro plan's $43 for 200,000 Credits prices a $0.30/M
	# input token at $0.0000000858 (list USD/M * 0.086). Peak list prices are
	# used; the limited-time night discount is not modelled.
	my %alibaba_subscription_prices = (
		'qwen4-max'                => [ 1.50, 4.50 ],
		'qwen3.8-max'              => [ 2.00, 6.00 ],
		'qwen3.8-flash'            => [ 0.15, 0.47 ],
		'qwen3.7-max'              => [ 2.50, 7.50 ],
		'qwen3.7-plus'             => [ 0.40, 1.60 ],
		'qwen3.6-flash'            => [ 0.25, 1.50 ],
		'qwen3.6-plus'             => [ 0.50, 3.00 ],   # docs' worked example; not in Personal /models
		'deepseek-v4.1-flash-1214' => [ 0.30, 1.20 ],
		'deepseek-v4.1-flash-1017' => [ 0.30, 1.20 ],
		'deepseek-v4.1-flash'      => [ 0.30, 1.20 ],
		'deepseek-v4-pro'          => [ 2.40, 4.80 ],
		'deepseek-v4-pro-0813'     => [ 1.32, 3.96 ],
		'deepseek-v4-flash-0731'   => [ 0.44, 1.32 ],
		'glm-5.4'                  => [ 1.40, 4.40 ],
		'glm-5.3'                  => [ 1.40, 4.40 ],
		'glm-5.2'                  => [ 1.40, 4.40 ],
	);
	return [
		{ id => 'ollama',     label => 'Ollama (local)',        keys => [ [ 'ollama_key', 'API key (optional)' ] ] },
		{ id => 'cloudflare', label => 'Cloudflare Workers AI', keys => [ [ 'cloudflare_account', 'Account ID' ], [ 'cloudflare_token', 'API token' ] ] },
		{ id => 'openai',     label => 'OpenAI',                keys => [ [ 'openai_key', 'API key' ] ],
			models => [ qw/gpt-4o gpt-4o-mini gpt-4.1 gpt-4.1-mini o3-mini o1 gpt-image-1/ ] },
		{ id => 'anthropic',  label => 'Anthropic (Claude)',    keys => [ [ 'anthropic_key', 'API key' ] ],
			models => [ qw/claude-sonnet-4-20250514 claude-opus-4-20250514 claude-3-7-sonnet-latest claude-3-5-sonnet-latest claude-3-5-haiku-latest/ ] },
		{ id => 'google',     label => 'Google (Gemini)',       keys => [ [ 'google_key', 'API key' ] ],
			models => [ qw/gemini-2.5-pro gemini-2.5-flash gemini-2.0-flash gemini-2.5-flash-image gemini-2.5-flash-image-preview veo-3.0-generate-preview veo-3.1-generate-preview/ ] },
		{ id => 'xai',        label => 'xAI (Grok)',            keys => [ [ 'xai_key', 'API key' ] ],
			models => [ qw/grok-3 grok-3-mini grok-2-1212/ ] },
		{ id => 'deepseek',   label => 'DeepSeek',              keys => [ [ 'deepseek_key', 'API key' ] ],
			# The ids must match DeepSeek's API exactly; its /models lists these two
			# (deepseek-flash is V4.1 Flash, deepseek-v4-pro the pro).
			models => [ qw/deepseek-flash deepseek-v4-pro/ ] },
		{ id => 'alibaba',    label => 'Alibaba (Qwen)',        keys => [ [ 'alibaba_key', 'API key' ] ],
			# DashScope's OpenAI-compatible mode (the international site this house
			# reaches). The ids are Model Studio's own; a chat model is reached as
			# alibaba:<id>. Only ids that still carry the Singapore-region new-user
			# free trial are listed: Alibaba removed the free quota from the older
			# ones on 2026-10-29 (qwen-max, qwen-plus, qwen-turbo, qwen-long,
			# qwen3-max, qwen3-coder-plus, qwen-vl-plus, qwen-vl-max, qwen-flash)
			# and 2026-11-19 (qwen3.7-flash, qwen3.7-max), so a new account gets no
			# free tokens for them. trial_models names the ids that still do;
			# ai_model_trial reads it and the pickers say "free trial", so a
			# model's price is never a guess. Each model has its own ~1M-token,
			# 90-day quota, so an exhausted one is swapped for another, not topped up.
			# deepseek-v4.1-flash is a paid third-party model on Model Studio (no
			# trial quota), kept beside the trial Qwen ids so the Coding agent can
			# reach the same DeepSeek family it already uses through Ollama Cloud.
			models => [ qw/qwen4-max qwen3.7-plus qwen3.8-flash qwen3.8-omni-flash deepseek-v4.1-flash/ ],
			trial_models => [ qw/qwen4-max qwen3.7-plus qwen3.8-flash qwen3.8-omni-flash/ ] },
		{ id => 'alibaba_subscription', label => 'Alibaba (subscription)', keys => [ [ 'alibaba_subscription_key', 'API key' ] ],
			# Alibaba Token Plan (Personal) subscription: its dedicated sk-sp- key
			# reaches the token-plan OpenAI-compatible gateway instead of the
			# pay-as-you-go DashScope one. Billed in Credits: the Pro plan is $43 a
			# month for 200,000 Credits. No free trial; the prices and plan are read
			# by Ai3 to turn JawnOS token spend into Credits and dollars.
			models => [ @alibaba_subscription_models, @alibaba_subscription_media_models ],
			model_specs => \%alibaba_subscription_media_specs,
			prices => \%alibaba_subscription_prices,
			plan => { name => 'Token Plan Personal Pro', price_usd => 43, credits => 200000, credits_per_list_usd => 400 } },
		{ id => 'mistral',    label => 'Mistral',               keys => [ [ 'mistral_key', 'API key' ] ],
			models => [ qw/mistral-large-latest mistral-small-latest codestral-latest/ ] },
		{ id => 'cohere',     label => 'Cohere',                keys => [ [ 'cohere_key', 'API key' ] ],
			# compatibility API chat ids; check /models before bumping
			models => [ qw/command-a-plus-05-2026 command-a-03-2025/ ] },
		{ id => 'groq',       label => 'Groq',                  keys => [ [ 'groq_key', 'API key' ] ],
			models => [ qw/llama-3.3-70b-versatile llama-3.1-8b-instant mixtral-8x7b-32768 whisper-large-v3-turbo playai-tts/ ] },
		{ id => 'openrouter', label => 'OpenRouter',            keys => [ [ 'openrouter_key', 'API key' ] ],
			models => [ qw{openai/gpt-4o anthropic/claude-3.5-sonnet meta-llama/llama-3.3-70b-instruct google/gemini-2.0-flash-001} ] },
		{ id => 'opencode',   label => 'OpenCode (Go / Console)', keys => [ [ 'opencode_key', 'API key' ] ],
			# OpenCode's Console gateway is OpenAI-compatible. Models are reached as
			# opencode:<id>. The fallback list is the gateway's own /models snapshot;
			# Ai2's ai_opencode_catalogue refreshes it from
			# https://opencode.ai/inference/v1/models, where a text price of 0 both
			# ways is free and those ids are named in free_models.
			models => [ @opencode_models, @opencode_free ],
			free_models => \@opencode_free },
		@{ &ai_providers_custom() },
	];
}

# The custom OpenAI-compatible endpoints as provider rows, in the same shape
# the built-in providers take. A provider's models stay a name list and its
# per-model metadata sits in model_specs, so the catalogue and caps reader can
# show display_name and carry max_tokens, reasoning_effort and capabilities.
sub ai_providers_custom {
	my @out;
	foreach my $ep ( @{ &ai_custom_endpoints() } ) {
		my %specs;
		foreach my $m ( @{ $ep->{'models'} || [] } ) {
			$specs{ $m->{'name'} } = $m if defined $m->{'name'} && length $m->{'name'};
		}
		push @out, {
			id => $ep->{'id'},
			label => $ep->{'label'},
			keys => [ [ $ep->{'key_setting'}, 'API key' ] ],
			models => [ map { $_->{'name'} } @{ $ep->{'models'} || [] } ],
			model_specs => \%specs,
			base_url => $ep->{'base_url'},
			custom => 1,
		};
	}
	return \@out;
}

# Every setting name that holds a secret, so a panel can tell a key from a value.
sub ai_key_settings {
	return map { $_->[0] } map { @{ $_->{'keys'} } } @{ &subs::ai_providers() };
}

# Whether a provider can answer here at all: the key (or account) it needs is
# entered, and for the local Ollama the daemon is actually running. "Valid"
# beyond that is only knowable by calling it - the bucket tracker already stands
# down an account that answered with no credit, and the Plat panel hides those
# paid models. The model lists only offer providers that pass this.
sub ai_provider_ready {
	my ($id) = @_;
	return 0 unless defined $id && length $id;
	# a peer's own Ollama we hold a cached model list for is offered by its device
	return 1 if $id =~ /^ollama:/;
	# Ollama's cloud is not a row in ai_providers: it reuses the local Ollama
	# card's key, and a direct call needs nothing else. Ready when that key is set.
	if ($id eq 'ollama_cloud') {
		my $values = &subs::settings_grabber({ app => 'mail', settings => [ 'ollama_key' ] });
		my $v = $values->{'ollama_key'};
		return (defined $v && length $v) ? 1 : 0;
	}
	my ($p) = grep { ($_->{'id'} || '') eq $id } @{ &subs::ai_providers() };
	return 0 unless $p;
	if ($id eq 'ollama') {
		my $ua = Mojo::UserAgent->new(connect_timeout => 2, inactivity_timeout => 3, request_timeout => 4);
		my $res = eval { $ua->get('http://localhost:11434/api/tags')->result };
		return ($res && $res->is_success) ? 1 : 0;
	}
	my $values = &subs::settings_grabber({ app => 'mail', settings => [ map { $_->[0] } @{ $p->{'keys'} || [] } ] });
	foreach my $k ( @{ $p->{'keys'} || [] } ) {
		my $v = $values->{ $k->[0] };
		return 0 unless defined $v && length $v;
	}
	return 1;
}

# A provider with an account on file: at least one of the settings it needs is
# filled in. Ollama's key is optional, so a bare local daemon has no account and
# does not count; passing $values avoids re-reading the settings per provider.
sub ai_provider_registered {
	my ($provider, $values) = @_;
	return 0 unless ref $provider eq 'HASH';
	$values ||= &subs::settings_grabber({ app => 'mail', settings => [ map { $_->[0] } @{ $provider->{'keys'} || [] } ] });
	foreach my $k ( @{ $provider->{'keys'} || [] } ) {
		my $v = $values->{ $k->[0] };
		return 1 if defined $v && length $v;
	}
	return 0;
}

# The model choices, grouped by provider, for the dropdowns. Ollama and
# Cloudflare are read live; the rest are the fixed lists above.
#
# A model whose name marks it uncensored (dolphin, abliterated, unfiltered,
# venice...): the one name signal for adult content. Configure -> Plat -> AI ->
# NSFW models marks more explicitly.
sub _ai_model_nsfw_name {
	my ($name) = @_;
	my $n = lc(defined $name && !ref $name ? "$name" : '');
	return 0 unless length $n;
	return $n =~ /(?:uncensor|abliterat|nsfw|unfiltered|venice|(?:^|[\s._\/-])dolphin)/ ? 1 : 0;
}

# Which of chat / vision / image / audio a model can serve, so a role only offers
# models that fit it: a text chatbot is not offered a vision-only model, and the
# Vision role is not offered a plain text one. A name is the only signal for most
# providers, so this is a heuristic and errs toward 'chat'.
sub ai_model_caps_by_name {
	my ($name) = @_;
	my @caps = &_ai_model_caps_by_name_base($name);
	push @caps, 'nsfw' if &_ai_model_nsfw_name($name) && !grep { $_ eq 'nsfw' } @caps;
	return @caps;
}

sub _ai_model_caps_by_name_base {
	my ($name) = @_;
	my $n = lc($name || '');
	# Alibaba Token Plan's media families name their kind directly (qwen-image-3.0-pro,
	# wan2.7-image-pro, wan3.0-video, happyhorse-1.1-t2v, happywan, qwen-audio-3.0-tts-plus)
	# rather than using the generic keywords below, so recognise them first.
	return ('image','image-edit') if $n =~ /^(?:qwen-image-3\.0-pro|qwen-image-2\.1-pro|qwen-image-2\.1-turbo|qwen-image-2\.0-pro|qwen-image-2\.0|qwen-image-3\.0)$/;
	return ('image') if $n =~ /^wan2\.7-image(?:-pro)?$/;
	return ('video-gen') if $n =~ /^(?:wan3\.0-video|happyhorse-[0-9.]+-(?:t2v|i2v|r2v)|happywan)$/;
	return ('audio-gen') if $n =~ /^qwen-audio-[0-9.]+-tts/;
	return ('audio') if $n =~ /^qwen-audio-[0-9.]+-asr/;
	# Edit-capable names are recognised before the plain image family so a
	# model that takes a picture in is not swallowed by the text-to-image regex.
	return ('image','image-edit') if $n =~ /(gpt-image|gemini-[0-9.]+-(?:flash|pro)-image|nano-banana|image-edit|image_edit)/i;
	return ('image-edit') if $n =~ /(img2img|image-to-image|inpaint|kontext|qwen-image-edit)/i;
	return ('image') if $n =~ /(dall-e|stable-?diffusion|sdxl|sd3|flux|imagen|playground-v2|kandinsky|dreamshaper|lucid|phoenix|text-to-image|text2image)/;
	return ('video-gen') if $n =~ /(veo|runway|sora|video-?gen|text-?to-?video|image-?to-?video|stable-?video|kling|luma|mochi|pika|wan-?video|haiper|flux-?video)/;
	return ('audio-gen') if $n =~ /(musicgen|audio-?gen|music-?gen|audio-?lm|suno|riffusion|stable-?audio|bark|elevenlabs|melod|melotts|aura-|\btts\b|speech-?synth)/;
	return ('audio') if $n =~ /(whisper|asr|transcri|speech-to-text|\bstt\b|deepgram|nova-?2|parakeet)/;
	return ('other') if $n =~ /(embed|rerank|\bbge\b|resnet|distilbert|sst-2|translat|m2m100|indictrans|guard|smart-turn|moderation)/;
	return ('vision') if $n =~ /(llava|bakllava|moondream|minicpm-?v|cogvlm|pixtral|qwen2-?vl|qwen2\.5-?vl|qwen2\.5vl|internvl|llama-?3\.2-vision|vision|(?:^|[-_.])vl\d*(?:$|[-_.]))/;
	return ('chat', 'vision') if $n =~ /(gpt-4o|gpt-4\.1|claude|gemini|gemma3|gemma4|grok-2-vision|grok-vision|llama-?4|mistral-small-?3(?:\.\d+)?|phi-?4-multimodal|deepseek-(?:v[0-9.]+-)?flash|qwen4|qwen3\.7-plus|qwen3\.8-omni)/;
	return ('chat');
}

sub ai_model_caps_by_task {
	my ($task) = @_;
	my $t = lc($task || '');
	return ('image-edit') if $t =~ /image-to-image|img2img|inpaint|image editing|image edit/;
	return ('image') if $t =~ /text-to-image|image generation/;
	return ('video-gen') if $t =~ /text-to-video|video generation|image-to-video/;
	return ('audio-gen') if $t =~ /audio generation|text-to-audio|music|text-to-speech|\btts\b/;
	return ('vision') if $t =~ /image-to-text|visual question|image classification|object detection|vision/;
	return ('audio') if $t =~ /speech|audio|asr|text-to-speech|tts/;
	return ('chat') if $t =~ /text generation|conversational|summariz|chat/;
	return ('other');
}

sub ai_model_caps {
	my ($provider, $name, $meta) = @_;
	# A provider that states a model's capabilities itself outranks the name
	# guess: Ollama reports completion / vision / tools / thinking / embedding per
	# model, which is how a cloud model whose name says nothing
	# (deepseek-v4.1-flash:cloud) still reaches the Vision list.
	if (ref $meta eq 'HASH' && ref $meta->{'capabilities'} eq 'ARRAY') {
		my %c = map { $_ => 1 } @{ $meta->{'capabilities'} };
		my @caps;
		push @caps, 'other'  if $c{'embedding'};
		push @caps, 'chat'   if $c{'completion'};
		push @caps, 'vision' if $c{'vision'};
		push @caps, 'nsfw'   if &_ai_model_nsfw_name($name) && !grep { $_ eq 'nsfw' } @caps;
		return @caps if @caps;
	}
	if (defined $provider && &ai_provider_is_custom($provider)) {
		my $spec = (ref $meta eq 'HASH' && ref $meta->{'capabilities'} eq 'HASH')
			? $meta : &ai_custom_model_spec($provider . ':' . (defined $name ? $name : ''));
		return &_ai_custom_model_caps($spec, $name) if ref $spec eq 'HASH';
	}
	elsif (ref $meta eq 'HASH' && ref $meta->{'capabilities'} eq 'HASH') {
		return &_ai_custom_model_caps($meta, $name);
	}
	my $task = '';
	if (ref $meta eq 'HASH' && defined $meta->{'task'}) {
		# Cloudflare's search returns task as an object { id, name } in some versions
		$task = ref $meta->{'task'} eq 'HASH' ? ($meta->{'task'}->{'name'} || $meta->{'task'}->{'id'} || '') : $meta->{'task'};
		$task = '' if ref $task;
	}
	if ($provider eq 'cloudflare' && $task) {
		my @caps = &ai_model_caps_by_task($task);
		# An edit-capable model is offered to the Image-editing role even when
		# Cloudflare files it under a generation task, so its name still adds it.
		push @caps, 'image-edit'
			if $name =~ qr/img2img|image-to-image|inpaint|kontext|image-edit/i
			&& !grep { $_ eq 'image-edit' } @caps;
		push @caps, 'nsfw' if &_ai_model_nsfw_name($name) && !grep { $_ eq 'nsfw' } @caps;
		return @caps;
	}
	my $family = (ref $meta eq 'HASH' && ref $meta->{'details'} eq 'HASH') ? ($meta->{'details'}->{'family'} || '') : '';
	return &ai_model_caps_by_name($family ? ($name . ' ' . $family) : $name);
}

# Which provider a model id points at. A bare name (and a :cloud one) goes to
# Ollama; @cf/... to Cloudflare; the rest are "provider:model".
sub ai_model_provider {
	my ($model) = @_;
	return 'cloudflare' if $model =~ /^\@cf/;
	# a peer's own Ollama: @<device>/<model>, so a model can be picked by the
	# machine that runs it
	return 'ollama_remote' if $model =~ /^\@[^\/]+\/.+$/;
	# Ollama's cloud, called directly at ollama.com with the API key: it needs no
	# local daemon, so every device can use it. The name after the prefix is the
	# upstream id (gemma4:31b), not the local :cloud alias.
	return 'ollama_cloud' if $model =~ /^ollama_cloud:/;
	if ($model =~ /^([a-z][a-z0-9_]*):/) {
		my $id = $1;
		return $id if grep { $_ eq $id } qw/openai anthropic google xai mistral cohere groq openrouter deepseek opencode alibaba alibaba_subscription/;
		return $id if &ai_provider_is_custom($id);
	}
	return 'ollama';
}

# The machine a @<device>/<model> names, or ''.
sub ai_model_device {
	my ($model) = @_;
	return $1 if $model =~ /^\@([^\/]+)\/.+$/;
	return '';
}

# The billing bucket a model draws on. Local Ollama and Cloudflare (its plan is
# included) are free; an Ollama :cloud model and every third-party provider cost,
# except a model its provider names as free (OpenCode's free_models).
sub ai_model_bucket {
	my ($model) = @_;
	my $provider = &ai_model_provider($model);
	return 'ollama_cloud' if ($provider eq 'ollama' || $provider eq 'ollama_remote') && $model =~ /:cloud\b/i;
	return $provider;
}

sub ai_model_paid {
	my ($model) = @_;
	my $bucket = &ai_model_bucket($model);
	return 0 if $bucket eq 'cloudflare' || $bucket eq 'ollama' || $bucket eq 'ollama_remote';
	# a provider may name models it serves at no charge (OpenCode's free ids); the
	# bucket stays the provider's, so an account out of credit hides only the rest
	my $provider = &ai_model_provider($model);
	my ($name) = $model =~ /^[a-z][a-z0-9_]*:(.+)$/;
	$name = $model unless defined $name;
	# OpenCode's own catalogue is authoritative once it has been read: a model it
	# prices at 0 both ways is free, and one it no longer prices free is not. The
	# static list answers only when no live copy has been cached yet.
	if ($provider eq 'opencode') {
		my $live = eval { &subs::ai_opencode_catalogue_cached() };
		if (ref $live eq 'HASH' && ref $live->{'free_models'} eq 'ARRAY') {
			return (grep { $_ eq $name } @{ $live->{'free_models'} }) ? 0 : 1;
		}
	}
	my ($p) = grep { ($_->{'id'} || '') eq $provider } @{ &ai_providers() };
	if ($p && ref $p->{'free_models'} eq 'ARRAY') {
		return 0 if grep { $_ eq $name } @{ $p->{'free_models'} };
	}
	return 1;
}

# Whether a model is served on a provider's new-user free trial: a finite,
# expiring quota (Alibaba's is about one million tokens per model for 90 days),
# not one of the free-forever ids in free_models. Only the provider knows how
# much quota is left, so the app names the trial models and reads a
# quota-exhausted error; a person is never left guessing whether a listed model
# is free.
sub ai_model_trial {
	my ($model) = @_;
	my $provider = &ai_model_provider($model);
	my ($p) = grep { ($_->{'id'} || '') eq $provider } @{ &ai_providers() };
	return 0 unless $p && ref $p->{'trial_models'} eq 'ARRAY';
	my ($name) = $model =~ /^[a-z][a-z0-9_]*:(.+)$/;
	$name = $model unless defined $name;
	return (grep { $_ eq $name } @{ $p->{'trial_models'} }) ? 1 : 0;
}

sub ai_bucket_available {
	my ($bucket) = @_;
	return 1 unless $bucket;
	my $until = &subs::setting_grabber({ app => '__president', setting => 'ai_' . $bucket . '_unavailable' });
	return 1 unless $until && $until > &subs::rightNow();
	return 0;
}

sub ai_bucket_mark_unavailable {
	my ($bucket, $reason, $ms) = @_;
	return unless $bucket;
	$ms = $AI_UNAVAILABLE_FOR unless defined $ms && $ms > 0;
	&subs::setting_setter({ app => '__president', setting => 'ai_' . $bucket . '_unavailable', value => &subs::rightNow() + $ms });
	my $for = $ms >= 60000 ? int($ms / 60000 + 0.5) . ' min' : int($ms / 1000) . 's';
	&subs::say_it('AI: ' . $bucket . ' is paused for ' . $for . ' (' . substr($reason || '', 0, 80) . ')');
}

1;
