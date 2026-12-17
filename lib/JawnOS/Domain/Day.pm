package subs;

# Day: all-day appointments. A day is a date, not a session: its row carries
# the local midnight it starts at and the midnight after it, and no length a
# budget, the clothesline or a session reader may count as time spent. The
# house's own calendars - birthdays and holidays - are grown from the settings
# that already know them, one row a year, so a birthday, a holiday and a
# one-off wedding day all draw alike; only how many rows exist differs.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.

use strict;
use warnings;
use utf8;
use Digest::SHA qw(sha256_hex);

use Date::Parse;
use Mojo::JSON qw(decode_json encode_json);
use Time::Local;
use Time::Piece;

# The in-process memo that keeps a one-second timeline poll from asking the
# same date questions on every tick. A wider window (a drag, a month view) asks
# again; a fresh worker asks once.
our $day_covered_from;
our $day_covered_to;
our $day_checked_at;

# The two midnights a date spans, in the house's own zone. The end is stepped
# through the calendar, never by 86400000: a daylight-saving day is 23 or 25
# hours, and clock_zone_adopt is what makes both localtime and timelocal agree
# on the date the person reads.
sub day_span {
	my ($ms) = @_;
	$ms = &rightNow() unless defined $ms && $ms =~ /^\s*\d+(?:\.\d+)?\s*$/;
	my $zone = eval { &clock_zone_house() };
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $restore = eval { &clock_zone_adopt($zone) };
	my @lt = localtime(int($ms / 1000));
	my $start = eval { timelocal(0, 0, 0, $lt[3], $lt[4], $lt[5]) };
	if (!defined $start) {
		$start = int($ms / 1000) - (($lt[2] * 3600) + ($lt[1] * 60) + $lt[0]);
	}
	$start *= 1000;
	my $end = &calendar_shift($start, 1, 'day');
	$restore->() if ref $restore eq 'CODE';
	return ($start, $end);
}

# A row is an all-day event by its kind, never by a flag a reader may forget.
sub day_is {
	my $row = shift;
	return 0 unless ref $row eq 'HASH';
	return (($row->{'type'} // '') eq 'day') ? 1 : 0;
}

# The words a day row wears: its own item (a birthday's person, a holiday's
# name), then the app's name.
sub day_label {
	my ($row) = @_;
	$row = {} unless ref $row eq 'HASH';
	my $item = $row->{'item'};
	return $item if defined $item && $item =~ /\S/ && $item !~ /^\s*[\[{]/;
	return &format_name($row->{'app'} // '');
}

# One row per app, date and name. The name is in the key so two people born the
# same day (or two holidays on one date) do not share a uuid; the date is the
# local midnight so the same day is one row whichever machine writes it first.
sub day_uuid {
	my ($app, $start, $name) = @_;
	$app  = '' unless defined $app;
	$name = '' unless defined $name;
	return 'day' . substr(sha256_hex(join("\0", $app, int($start || 0), $name)), 0, 44);
}

# Whether a generated row was deleted on purpose. A deletion leaves a durable
# tombstone in sync_log until every machine has read it; while it is there the
# generator must not put the row back. Once it is purged the day may return,
# the same bargain every other generated row makes.
sub _day_tombstoned {
	my ($uuid) = @_;
	return 0 unless defined $uuid && length $uuid;
	my $row = eval { &db_query("select 1 from sync_log where tbl = 'appointments' and uuid = ? limit 1", $uuid)->hashes->[0] };
	return $row ? 1 : 0;
}

sub _day_seed_app {
	my ($app, $start) = @_;
	return if eval { &db_query("select 1 from settings where app = ? and setting = 'pos' limit 1", $app)->hashes->[0] };
	# The app is born on the first row it keeps: setting_initializer seeds its
	# colour, pos and visibility, which is what puts Birthdays, Holidays and
	# Calendar in Configure and in the start menu.
	eval { &setting_initializer($app, $start) };
}

sub _day_write {
	my (%o) = @_;
	my $app     = $o{'app'} // '';
	my $subtype = $o{'subtype'} // '';
	my $start   = $o{'start'};
	my $label   = $o{'label'} // '';
	my $name    = defined $o{'name'} ? $o{'name'} : $label;
	return 0 unless length $app && defined $start && $start =~ /^\d+$/;
	my ($span_start, $span_end) = &day_span($start);
	$start = $span_start;
	my $uuid = &day_uuid($app, $start, $name);
	return 0 if &_day_tombstoned($uuid);
	return 0 if eval { &db_query('select 1 from appointments where uuid = ? limit 1', $uuid)->hashes->[0] };
	&_day_seed_app($app, $start);
	my $settings = eval { &settings_grabber({ app => $app }) } || {};
	my $warranty = eval { &Manager::warranty_resolve(($settings->{'warranty'} || '-10y'), $start, 1) };
	my $now = &rightNow();
	my %row = (
		app            => $app,
		type           => 'day',
		subtype        => $subtype,
		timestamp      => $start,
		stop_timestamp => $span_end,
		# The sign is the same one a start/stop span wears: start - end, so a
		# reader that only knows the old columns still finds the two ends.
		duration       => $start - $span_end,
		item           => $label,
		project        => $settings->{'t_project'},
		pos            => $settings->{'pos'},
		warranty       => $warranty,
		device         => &device_setter(),
		server_time    => $now,
		uuid           => $uuid,
		source         => 'generated',
	);
	$row{'seen'}      = 'yes' if $start <= $now;
	$row{'stop_seen'} = 'yes' if $span_end <= $now;
	my $ok = eval { &db_insert('appointments', \%row) };
	return $ok ? 1 : 0;
}

# The saved birthday's month and day, read once from a leap-year anchor so a
# "February 29" keeps its leap day instead of being normalised to March 1 by a
# common-year anchor. Returns () when the text is not a date this house can read.
sub _day_birthday_month_day {
	my ($text) = @_;
	return () unless defined $text && $text =~ /\S/;
	my $leap_anchor = eval { timelocal(0, 0, 12, 1, 0, 100) };   # 1 January 2000
	$leap_anchor = 946728000 unless defined $leap_anchor;
	my $ms = eval { &resolve_when($text, $leap_anchor * 1000) };
	return () unless defined $ms;
	my @t = localtime(int($ms / 1000));
	my ($mon, $day) = ($t[4] + 1, $t[3]);
	return () unless $mon >= 1 && $mon <= 12 && $day >= 1 && $day <= 31;
	return ($mon, $day);
}

sub _day_birthday_rows {
	my ($from, $to) = @_;
	my $dir = eval { &birthday_directory() } || {};
	return 0 unless ref $dir eq 'HASH' && scalar keys %{$dir};
	my @f = localtime(int($from / 1000));
	my @t = localtime(int(($to > $from ? $to - 1 : $to) / 1000));
	my ($y0, $y1) = ($f[5] + 1900, $t[5] + 1900);
	my $made = 0;
	foreach my $name ( sort keys %{$dir} ) {
		my ($mon, $day) = &_day_birthday_month_day($dir->{$name});
		next unless $mon;
		my $label = eval { &format_name($name) } || $name;
		foreach my $y ( $y0 .. $y1 ) {
			my $last = &days_in_month($y, $mon);
			my $d = ($day > $last) ? $last : $day;   # a 29 February observes the 28th
			my $start = eval { timelocal(0, 0, 0, $d, $mon - 1, $y - 1900) };
			next unless defined $start;
			$start *= 1000;
			next if $start < $from || $start >= $to;
			$made += &_day_write(app => 'birthdays', subtype => 'birthday', start => $start, label => $label, name => $name);
		}
	}
	return $made;
}

sub _day_holiday_rows {
	my ($from, $to) = @_;
	my $days = eval { &holiday_days($from, $to) } || {};
	return 0 unless ref $days eq 'HASH' && scalar keys %{$days};
	my $made = 0;
	foreach my $key ( sort keys %{$days} ) {
		next unless $key =~ /^(\d{4})-(\d{2})-(\d{2})$/;
		my ($y, $mon, $day) = ($1 + 0, $2 + 0, $3 + 0);
		my $start = eval { timelocal(0, 0, 0, $day, $mon - 1, $y - 1900) };
		next unless defined $start;
		$start *= 1000;
		next if $start < $from || $start >= $to;
		my $label = $days->{$key};
		next unless defined $label && length $label;
		$made += &_day_write(app => 'holidays', subtype => 'holiday', start => $start, label => $label, name => $label);
	}
	return $made;
}

# The Calendar app is the maker, not the home of a day. A one-off day typed
# there is moved to the app its event name makes ("Christmas Eve" ->
# christmas_eve), so it appears as its own appointment in the timeline and the
# start menu. The row's uuid, notes, links and span are kept; only its home and
# the app_uuid that names the construct move.
sub day_rows_rehome {
	my $rows = eval {
		&db_query("select uuid, item, timestamp from appointments where type = 'day' and app = 'calendar' and item is not null and item != ''")->hashes
	} || [];
	my $moved = 0;
	foreach my $row ( @{$rows} ) {
		my $item = $row->{'item'} // '';
		next unless $item =~ /\S/;
		my $app = &unformat_name($item);
		next unless defined $app && length $app && $app ne 'calendar';
		&_day_seed_app($app, $row->{'timestamp'});
		my $app_uuid = eval { &construct_uuid($app) };
		my %set = (app => $app, server_time => &rightNow());
		$set{'app_uuid'} = $app_uuid if defined $app_uuid && length $app_uuid;
		&db_update('appointments', \%set, { uuid => $row->{'uuid'}, app => 'calendar' });
		$moved++;
	}
	return $moved;
}

# Grow the house calendars over the window a view is about to draw. Existing
# rows are left alone (an edit or a deletion sticks), and a deleted row's
# tombstone keeps it from coming back while the peers still know of it.
sub day_rows_ensure {
	my %o = @_;
	my $from = $o{'from'};
	my $to   = $o{'to'};
	$from = &rightNow() unless defined $from && $from =~ /^\s*-?\d+(?:\.\d+)?\s*$/;
	$to = &calendar_shift($from, 1, 'year') unless defined $to && $to =~ /^\s*-?\d+(?:\.\d+)?\s*$/;
	# The date arithmetic below is all localtime/timelocal, so run it in the
	# house's zone rather than the box's UTC.
	my $zone = eval { &clock_zone_house() };
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $restore = eval { &clock_zone_adopt($zone) };
	my ($span_start) = &day_span($from);
	my (undef, $span_end) = &day_span($to);
	if ($span_start >= $span_end) {
		$restore->() if ref $restore eq 'CODE';
		return 0;
	}
	my $now = &rightNow();
	if (defined $day_checked_at
		&& $now - $day_checked_at < 300000
		&& defined $day_covered_from && defined $day_covered_to
		&& $span_start >= $day_covered_from && $span_end <= $day_covered_to) {
		$restore->() if ref $restore eq 'CODE';
		return 0;
	}
	my $made = 0;
	$made += &day_rows_rehome();
	$made += &_day_birthday_rows($span_start, $span_end);
	$made += &_day_holiday_rows($span_start, $span_end);
	# The one-off calendar has no source but the person, so make sure its app
	# exists to be opened even before the first day is written there.
	&_day_seed_app('calendar', $now);
	# The memo is set only after the pass, so a failed pass is retried rather
	# than remembered as covered.
	$day_checked_at = $now;
	$day_covered_from = (!defined $day_covered_from || $span_start < $day_covered_from) ? $span_start : $day_covered_from;
	$day_covered_to   = (!defined $day_covered_to   || $span_end   > $day_covered_to)   ? $span_end   : $day_covered_to;
	$restore->() if ref $restore eq 'CODE';
	return $made;
}

1;
