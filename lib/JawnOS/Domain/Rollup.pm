package subs;

# The appointment rollup: a daily read model over the appointments log.
#
# `appointments` is one row per event, with an epoch-ms `timestamp` and an
# optional `stop_timestamp`. Questions like "how much time did I spend
# programming this week", "what time do I usually start dinner" or "how often
# did the pen run on Tuesday" are fast from a small per-day aggregate instead of
# a scan that casts and buckets every row.
#
# `appointments_daily` holds one row per house-zone day, app and type:
#
#   day        YYYY-MM-DD in the house zone (subs::clock_zone_house), never the
#              box's UTC day - the house clock is Eastern by default and the box
#              keeps UTC on purpose.
#   app, type  the row's own values, with NULL folded to '' so the unique index
#              (day, app, type) can replace a group instead of duplicating it.
#   count      every plausible appointment row on that day, stopped or open.
#   total_ms   the sum of max(0, stop_timestamp - timestamp) for the rows that
#              have both. A row with no stop, a stop before its start, or an
#              implausible stop adds 0.
#   first_ts   the earliest and latest raw epoch-ms timestamps in the group
#   last_ts    (min/max over plausible rows).
#
# `appointments_timeofday` answers "what time do I usually start dinner/lunch?":
# one row per app and kind (all, weekday or weekend). avg_start_min is the mean
# local start minute of day (0..1439, rounded) over the plausible PAST starts,
# count is how many contributed, and first_ts/last_ts are the earliest/latest
# raw timestamps. A future appointment is a plan, not a habit, so only rows at
# or before the clock count here.
#
# An instant is plausible only between 2000-01-01 and 365 days past the clock.
# The log keeps a storage-audit handful years in the future and a couple of
# negatives; a rollup must not mint a 3024 day from them. Rows outside the
# window are ignored and counted as `skipped`; an implausible stop contributes
# no duration but does not remove the row from its day. The future edge is wide
# on purpose: next month's appointments belong in the daily aggregate.
#
# Nothing here is synced: the table is derived from `appointments`, so every
# machine builds its own. A refresh re-aggregates from the source, so a row
# deleted or edited upstream disappears on the next pass - there is no
# incremental bookkeeping to get out of step.
#
# The first run is a full backfill, recorded by the `__president/rollup_ready`
# setting; every later refresh re-aggregates only the days it is asked for.
# JawncodeTick.pm calls `rollup_refresh(days => 2)` from the house scheduler, so
# the last two house days stay current at the tick's cadence, and
# scripts/rollup_refresh.pl is the one-shot ops entry (`--full`, `--check`).
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use POSIX ();
use Time::Local ();

my $ROLLUP_APP   = '__president';
my $ROLLUP_READY = 'rollup_ready';
my $ROLLUP_DAYS  = 2;

# 2000-01-01T00:00:00Z, the width of a day, and how far ahead of the clock an
# appointment may sit and still count. The future edge includes next month's
# plan; a 3024 audit instant is still far outside it.
my $MIN_TS      = 946_684_800_000;
my $DAY_MS      = 86_400_000;
my $FUTURE_DAYS = 365;

my $CREATE_TABLE = q{
	create table if not exists appointments_daily (
		day VARCHAR(10),
		app VARCHAR(500),
		type VARCHAR(500),
		count INTEGER DEFAULT 0,
		total_ms INTEGER DEFAULT 0,
		first_ts VARCHAR(25),
		last_ts VARCHAR(25)
	)
};

my $CREATE_INDEX = q{
	create unique index if not exists idx1_appointments_daily
		on appointments_daily (day, app, type)
};

my $CREATE_TOD_TABLE = q{
	create table if not exists appointments_timeofday (
		app VARCHAR(500),
		kind VARCHAR(10),
		avg_start_min INTEGER DEFAULT 0,
		count INTEGER DEFAULT 0,
		first_ts VARCHAR(25),
		last_ts VARCHAR(25)
	)
};

my $CREATE_TOD_INDEX = q{
	create unique index if not exists idx1_appointments_timeofday
		on appointments_timeofday (app, kind)
};

# The house-zone day a row-time belongs to, as SQL. The zone is adopted for the
# whole refresh (clock_zone_adopt), so SQLite's localtime reads the house clock
# rather than the worker's TZ.
my $ROW_DAY = q{date(cast(timestamp as integer) / 1000, 'unixepoch', 'localtime')};

sub _rollup_max_ts {
	my ($now) = @_;
	$now = (defined $now && $now =~ /^\d+$/) ? 0 + $now : 0;
	return $now + $FUTURE_DAYS * $DAY_MS;
}

# The WHERE fragment that keeps only plausible instants. `between` excludes a
# NULL timestamp, which has no day to bucket into.
sub _rollup_valid_ts {
	my ($max) = @_;
	return "cast(timestamp as integer) between $MIN_TS and $max";
}

sub _rollup_invalid_ts {
	my ($max) = @_;
	return "(cast(timestamp as integer) <= 0"
		. " or cast(timestamp as integer) < $MIN_TS"
		. " or cast(timestamp as integer) > $max)";
}

# Duration is read only from a plausible stop. A 3024 stop is not a duration of
# a thousand years; it is a bad row, so it adds zero and the row keeps its count.
sub _rollup_duration {
	my ($max) = @_;
	return "case when stop_timestamp is not null and stop_timestamp <> '' "
		. "and cast(stop_timestamp as integer) between $MIN_TS and $max "
		. "then max(0, cast(stop_timestamp as integer) - cast(timestamp as integer)) "
		. "else 0 end";
}

# The local house-zone start minute of day, 0..1439, as SQL. The zone is adopted
# for the whole refresh, so SQLite's localtime reads the house clock.
sub _rollup_tod_minute {
	my $secs = "cast(timestamp as integer) / 1000";
	return "cast(strftime('%H', $secs, 'unixepoch', 'localtime') as integer) * 60"
		. " + cast(strftime('%M', $secs, 'unixepoch', 'localtime') as integer)";
}

sub _rollup_ready {
	my $value = eval {
		&subs::setting_grabber({ app => $ROLLUP_APP, setting => $ROLLUP_READY });
	};
	return defined $value && length $value ? 1 : 0;
}

sub _rollup_mark_ready {
	eval {
		&subs::setting_setter({
			app => $ROLLUP_APP, setting => $ROLLUP_READY,
			value => '1',
		});
	};
	return 1;
}

# The table and its unique index, created on demand. database/schema.sql has
# them and Migrations.pm brings them to an existing database; this is the
# belt-and-braces copy that lets the ops script run against a database whose
# migration has not reached it yet.
sub _rollup_ensure {
	my $table = eval { &subs::db_query($CREATE_TABLE) };
	my $index = eval { &subs::db_query($CREATE_INDEX) };
	my $tod_table = eval { &subs::db_query($CREATE_TOD_TABLE) };
	my $tod_index = eval { &subs::db_query($CREATE_TOD_INDEX) };
	return 0 unless $table && $index && $tod_table && $tod_index;
	return 1;
}

# The N house-zone calendar days ending at `now`, newest first. Anchoring each
# step at local noon keeps a DST transition from moving the calendar day.
sub _rollup_days($now, $days) {
	my @lt = localtime(int($now / 1000));
	return () unless @lt >= 6;
	my $noon = eval { Time::Local::timelocal(0, 0, 12, $lt[3], $lt[4], $lt[5]) };
	return () unless defined $noon;
	my @out;
	for my $back (0 .. $days - 1) {
		my @d = localtime($noon - $back * 86_400);
		push @out, POSIX::strftime('%Y-%m-%d', @d);
	}
	return @out;
}

sub _rollup_count {
	my ($sql, @bind) = @_;
	my $row = eval { &subs::db_query($sql, @bind)->hashes->[0] };
	return 0 + ($row && defined $row->{'n'} ? $row->{'n'} : 0);
}

# Rebuild the time-of-day table from the plausible PAST starts. Future
# appointments are a plan, not a habit, so they never contribute; an implausible
# instant is already outside the window. Ten kinds are written per app (all,
# weekday, weekend, and one per named day) with the rounded mean local start
# minute, so "what time do I usually start dinner on Saturday" has its own row.
# The caller owns the transaction when one is open; this only clears the table
# and inserts.
sub _rollup_tod_into_db($now) {
	my $cleared = eval { &subs::db_query('delete from appointments_timeofday') };
	my $built = eval {
		&subs::db_query(
			"insert or replace into appointments_timeofday (app, kind, avg_start_min, count, first_ts, last_ts) "
			. "select app, kind, cast(round(avg(start_min)) as integer), count(*), min(ts), max(ts) "
			. "from ( select ifnull(app, '') as app, cast(timestamp as integer) as ts, "
			. &_rollup_tod_minute() . " as start_min, "
			. "cast(strftime('%w', cast(timestamp as integer) / 1000, 'unixepoch', 'localtime') as integer) as dow "
			. "from appointments where cast(timestamp as integer) between $MIN_TS and $now ) a "
			. "join (select 'all' as kind union all select 'weekday' union all select 'weekend' "
			. "union all select 'sunday' union all select 'monday' union all select 'tuesday' "
			. "union all select 'wednesday' union all select 'thursday' union all select 'friday' "
			. "union all select 'saturday') k "
			. "on k.kind = 'all' "
			. "or (k.kind = 'weekday' and a.dow not in (0, 6)) "
			. "or (k.kind = 'weekend' and a.dow in (0, 6)) "
			. "or (k.kind = 'sunday' and a.dow = 0) "
			. "or (k.kind = 'monday' and a.dow = 1) "
			. "or (k.kind = 'tuesday' and a.dow = 2) "
			. "or (k.kind = 'wednesday' and a.dow = 3) "
			. "or (k.kind = 'thursday' and a.dow = 4) "
			. "or (k.kind = 'friday' and a.dow = 5) "
			. "or (k.kind = 'saturday' and a.dow = 6) "
			. "where a.start_min between 0 and 1439 "
			. "group by app, kind"
		);
	};

	my $error;
	unless ($cleared && $built) {
		$error = 'could not refresh appointments_timeofday';
		$error .= ': ' . $@ if $@;
	}
	my $rows = defined $error ? 0
		: &_rollup_count('select count(*) as n from appointments_timeofday');
	return { ok => defined $error ? 0 : 1, rows => $rows, error => $error };
}

# Re-aggregate the named house-zone days. Returns { ok, days, rows, tod_rows,
# skipped, error }; `skipped` is the implausible rows this pass ignored. The
# time-of-day table is global, so every pass rebuilds it too.
sub _rollup_days_into_db($day_list, $now) {
	my @day = @{$day_list};
	my $max = &_rollup_max_ts($now);
	return { ok => 1, days => 0, rows => 0, tod_rows => 0, skipped => 0, error => undef } unless @day;

	my ($db) = &subs::database_grabber();
	my $tx = 0;
	$tx = eval { $db->dbh->begin_work; 1 } if $db && $db->dbh->{AutoCommit};

	my $marks = join(', ', ('?') x @day);
	my $deleted = eval { &subs::db_query("delete from appointments_daily where day in ($marks)", @day) };
	my $inserted = eval {
		&subs::db_query(
			"insert or replace into appointments_daily (day, app, type, count, total_ms, first_ts, last_ts) "
			. "select $ROW_DAY as day, ifnull(app, '') as app, ifnull(type, '') as type, "
			. "count(*), sum(" . &_rollup_duration($max) . "), "
			. "min(cast(timestamp as integer)), max(cast(timestamp as integer)) "
			. "from appointments "
			. "where " . &_rollup_valid_ts($max) . " and $ROW_DAY in ($marks) "
			. "group by day, app, type",
			@day,
		);
	};
	my $tod = &_rollup_tod_into_db($now);

	my $error;
	if (!($deleted && $inserted)) {
		$error = 'could not refresh appointments_daily';
		$error .= ': ' . $@ if $@;
	}
	elsif (!($tod && $tod->{'ok'})) {
		$error = ($tod && defined $tod->{'error'}) ? $tod->{'error'}
			: 'could not refresh appointments_timeofday';
	}
	if ($tx) {
		if (defined $error) { eval { $db->dbh->rollback } }
		else                { eval { $db->dbh->commit } }
	}

	my $rows = defined $error ? 0
		: &_rollup_count("select count(*) as n from appointments_daily where day in ($marks)", @day);
	my $tod_rows = defined $error ? 0 : ($tod ? $tod->{'rows'} : 0);
	my $skipped = defined $error ? 0
		: &_rollup_count(
			"select count(*) as n from appointments where " . &_rollup_invalid_ts($max)
			. " and $ROW_DAY in ($marks)",
			@day,
		);
	return {
		ok       => defined $error ? 0 : 1,
		days     => scalar @day,
		rows     => $rows,
		tod_rows => $tod_rows,
		skipped  => $skipped,
		error    => $error,
	};
}

# A full backfill: drop the derived rows and rebuild every plausible day the log
# holds, then rebuild the time-of-day table. Clearing first is also what removes
# a bogus day an older build minted from a bad timestamp.
sub _rollup_full_into_db($now) {
	my $max = &_rollup_max_ts($now);
	my ($db) = &subs::database_grabber();
	my $tx = 0;
	$tx = eval { $db->dbh->begin_work; 1 } if $db && $db->dbh->{AutoCommit};

	my $cleared = eval { &subs::db_query('delete from appointments_daily') };
	my $built = eval {
		&subs::db_query(
			"insert or replace into appointments_daily (day, app, type, count, total_ms, first_ts, last_ts) "
			. "select $ROW_DAY as day, ifnull(app, '') as app, ifnull(type, '') as type, "
			. "count(*), sum(" . &_rollup_duration($max) . "), "
			. "min(cast(timestamp as integer)), max(cast(timestamp as integer)) "
			. "from appointments "
			. "where " . &_rollup_valid_ts($max) . " "
			. "group by day, app, type"
		);
	};
	my $tod = &_rollup_tod_into_db($now);

	my $error;
	if (!($cleared && $built)) {
		$error = 'could not rebuild appointments_daily';
		$error .= ': ' . $@ if $@;
	}
	elsif (!($tod && $tod->{'ok'})) {
		$error = ($tod && defined $tod->{'error'}) ? $tod->{'error'}
			: 'could not rebuild appointments_timeofday';
	}
	if ($tx) {
		if (defined $error) { eval { $db->dbh->rollback } }
		else                { eval { $db->dbh->commit } }
	}

	my $rows = defined $error ? 0
		: &_rollup_count('select count(*) as n from appointments_daily');
	my $days = defined $error ? 0
		: &_rollup_count('select count(distinct day) as n from appointments_daily');
	my $tod_rows = defined $error ? 0 : ($tod ? $tod->{'rows'} : 0);
	my $skipped = defined $error ? 0
		: &_rollup_count('select count(*) as n from appointments where ' . &_rollup_invalid_ts($max));
	return {
		ok       => defined $error ? 0 : 1,
		days     => $days,
		rows     => $rows,
		tod_rows => $tod_rows,
		skipped  => $skipped,
		error    => $error,
	};
}

# Run the work with the house zone adopted, then put the old zone back. The
# house day is the one thing this module must not get from the box.
sub _rollup_in_zone($work) {
	my $zone = eval { &subs::clock_zone_house() };
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $restore = eval { &subs::clock_zone_adopt($zone) };
	my ($result, $error);
	{
		local $@;
		$result = eval { $work->() };
		$error = $@;
	}
	if (ref $restore eq 'CODE') {
		eval { $restore->() };
	}
	if (defined $error && length $error) {
		return {
			ok => 0, days => 0, rows => 0, skipped => 0,
			error => ($error =~ s/\s+/ /gr),
		};
	}
	return $result if ref $result eq 'HASH';
	return { ok => 0, days => 0, rows => 0, skipped => 0, error => 'the rollup returned no result' };
}

# Rebuild everything and record that the first full pass has happened.
sub rollup_rebuild(%opts) {
	my $now = $opts{'now'};
	$now = eval { &subs::rightNow() } unless defined $now && $now =~ /^\d+$/;
	$now = 0 unless defined $now;
	my $result = _rollup_in_zone(sub {
		return { ok => 0, days => 0, rows => 0, skipped => 0, error => 'the rollup table could not be created' }
			unless &_rollup_ensure();
		return &_rollup_full_into_db($now);
	});
	&_rollup_mark_ready() if $result && $result->{'ok'};
	return $result;
}

# Re-aggregate the affected days. The first run (no marker yet) is a full
# backfill; after that only the requested days are touched. Pass `full => 1` to
# force a rebuild, `days => N` to widen or narrow the window, or `now => ms` to
# pin the day boundary (tests and backfills).
sub rollup_refresh(%opts) {
	my $full = $opts{'full'} ? 1 : 0;
	$full = 1 unless $full || &_rollup_ready();
	return &rollup_rebuild(%opts) if $full;

	my $days = $opts{'days'};
	$days = $ROLLUP_DAYS unless defined $days && $days =~ /^\d+$/ && $days > 0;
	# Keep the IN-list under SQLite's default variable limit; a wider rebuild is
	# --full's job.
	$days = 900 if $days > 900;
	my $now = $opts{'now'};
	$now = eval { &subs::rightNow() } unless defined $now && $now =~ /^\d+$/;
	$now = 0 unless defined $now;

	return _rollup_in_zone(sub {
		return { ok => 0, days => 0, rows => 0, skipped => 0, error => 'the rollup table could not be created' }
			unless &_rollup_ensure();
		my @day = &_rollup_days($now, $days);
		return { ok => 0, days => 0, rows => 0, skipped => 0, error => 'the house clock could not be read' }
			unless @day;
		return &_rollup_days_into_db(\@day, $now);
	});
}

# The ops summary: is the table there, is it marked ready, does its newest
# VALID day cover the newest valid appointment, and does it hold days a bad
# timestamp minted? `stale` is the one a cron check keys on.
#
# The latest query is bounded to the same plausible window as the aggregation.
# An unbounded MAX once let a 15-digit audit timestamp return a NULL day (so the
# real latest read "none") and let a 3024 day become the rollup's latest.
sub rollup_check(%opts) {
	my $now = $opts{'now'};
	$now = eval { &subs::rightNow() } unless defined $now && $now =~ /^\d+$/;
	$now = 0 unless defined $now;
	my $max = &_rollup_max_ts($now);
	my %out = (
		ok => 1, ready => 0, table => 0, marker => 0, stale => 0,
		rows => 0, days => 0, latest => undef, rollup_latest => undef,
		tod_table => 0, tod_rows => 0,
		bogus_days => 0, implausible => 0, error => undef,
	);
	my $exists = eval {
		&subs::db_query(
			q{select 1 from sqlite_master where type = 'table' and name = 'appointments_daily'}
		)->hashes->[0];
	};
	unless ($exists) {
		$out{'stale'} = 1;
		return \%out;
	}
	$out{'table'} = 1;
	# The time-of-day rollup lands beside the daily one; report its presence and
	# size, but let the daily table's freshness drive `stale` (an older database
	# that has not run the migration yet is not a reason to fail a cron check).
	my $tod_exists = eval {
		&subs::db_query(
			q{select 1 from sqlite_master where type = 'table' and name = 'appointments_timeofday'}
		)->hashes->[0];
	};
	$out{'tod_table'} = $tod_exists ? 1 : 0;
	$out{'ready'} = $out{'marker'} = &_rollup_ready();
	$out{'stale'} = 1 unless $out{'marker'};

	my $valid = &_rollup_valid_ts($max);
	my $invalid = &_rollup_invalid_ts($max);
	my $result = _rollup_in_zone(sub {
		my $rows = eval { &subs::db_query('select count(*) as n from appointments_daily')->hashes->[0] };
		my $days = eval { &subs::db_query('select count(distinct day) as n from appointments_daily')->hashes->[0] };
		my $tod_rows = $out{'tod_table'}
			? eval { &subs::db_query('select count(*) as n from appointments_timeofday')->hashes->[0] }
			: { n => 0 };
		my $appt = eval { &subs::db_query("select count(*) as n from appointments where $valid")->hashes->[0] };
		my $implausible = eval { &subs::db_query("select count(*) as n from appointments where $invalid")->hashes->[0] };
		unless ($rows && $days && $tod_rows && $appt && $implausible) {
			return { ok => 0, error => 'could not read the appointment rollup' };
		}
		my $latest = eval {
			&subs::db_query(
				"select $ROW_DAY as day from appointments where $valid "
				. "order by cast(timestamp as integer) desc limit 1"
			)->hashes->[0];
		};
		my @m = localtime(int($max / 1000));
		my $max_day = POSIX::strftime('%Y-%m-%d', @m);
		my $rollup_latest = eval {
			&subs::db_query(
				q{select max(day) as day from appointments_daily where day >= ? and day <= ?},
				'2000-01-01', $max_day,
			)->hashes->[0];
		};
		my $bogus = eval {
			&subs::db_query(
				q{select count(distinct day) as n from appointments_daily where day < ? or day > ?},
				'2000-01-01', $max_day,
			)->hashes->[0];
		};
		$out{'rows'} = 0 + ($rows->{'n'} // 0);
		$out{'days'} = 0 + ($days->{'n'} // 0);
		$out{'tod_rows'} = 0 + ($tod_rows->{'n'} // 0);
		$out{'implausible'} = 0 + ($implausible->{'n'} // 0);
		my $appt_rows = 0 + ($appt->{'n'} // 0);
		$out{'latest'} = $latest ? $latest->{'day'} : undef;
		$out{'rollup_latest'} = $rollup_latest ? $rollup_latest->{'day'} : undef;
		$out{'bogus_days'} = $bogus ? 0 + ($bogus->{'n'} // 0) : 0;
		$out{'stale'} = 1 if $appt_rows > 0 && $out{'rows'} == 0;
		if (defined $out{'latest'} && length $out{'latest'}) {
			$out{'stale'} = 1
				unless defined $out{'rollup_latest'} && length $out{'rollup_latest'}
					&& $out{'rollup_latest'} ge $out{'latest'};
		}
		$out{'stale'} = 1 if $out{'bogus_days'} > 0;
		return { ok => 1 };
	});
	if (ref $result eq 'HASH' && !$result->{'ok'}) {
		$out{'ok'} = 0;
		$out{'stale'} = 1;
		$out{'error'} = $result->{'error'};
	}
	return \%out;
}

1;
