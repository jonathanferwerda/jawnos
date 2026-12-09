# tests-for: lib/JawnOS/Domain/Resolve.pm perl/help.pl
# covers:    The clustered usual-time reader behind the Clock and the Guide.
#           usual_times_for takes the busiest hours, so a habit that falls twice
#           a day yields two times; `kind` narrows to a named day, weekdays or
#           the weekend; and only past records count, so a future plan never
#           becomes a habit. The Guide prefers these clusters over the rollup's
#           single mean and names each time.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Time::Local qw(timegm);
use POSIX qw(tzset);
use JawnOSTest;

subs::preload($_) for qw( rightNow db_query usual_times_for );

# Run the reader in UTC so the fixture's local clock is exact.
local $ENV{TZ} = 'UTC';
tzset();
my $NOW = timegm(0, 0, 12, 9, 11, 2026) * 1000;    # 2026-12-09 12:00 UTC
local *subs::rightNow = sub { return $NOW };

sub _at {
	my ($sec, $min, $hour, $mday, $mon, $year) = @_;
	return timegm($sec, $min, $hour, $mday, $mon, $year) * 1000;
}

&subs::db_query(q{delete from appointments where app in ('cluster_fixture', 'cluster_future_only')});
my @rows;
# Weekdays at 09:05 and 14:50, 2026-12-07 is a Monday; 12-02..12-04 are Wed-Fri.
for my $d ( [7, 11, 2026], [8, 11, 2026], [2, 11, 2026], [3, 11, 2026], [4, 11, 2026] ) {
	push @rows, [ 'cluster_fixture', _at(0, 5, 9, @{$d}), 'start' ];
	push @rows, [ 'cluster_fixture', _at(0, 50, 14, @{$d}), 'start' ];
}
# Weekends at 11:15 - inside the morning peak's two-hour window, so it is a
# weekend-only peak, not a third daily one.
for my $d ( [5, 11, 2026], [6, 11, 2026], [28, 10, 2026], [29, 10, 2026] ) {
	push @rows, [ 'cluster_fixture', _at(0, 15, 11, @{$d}), 'start' ];
}
# Future plans at 20:00 must not count as a habit, and neither must the audit
# handful before 2000.
for my $d ( [20, 11, 2026], [21, 11, 2026], [22, 11, 2026] ) {
	push @rows, [ 'cluster_fixture', _at(0, 0, 20, @{$d}), 'start' ];
	push @rows, [ 'cluster_future_only', _at(0, 0, 20, @{$d}), 'start' ];
}
for ( 1 .. 5 ) {
	push @rows, [ 'cluster_fixture', _at(0, 0, 20, 31, 11, 1999), 'start' ];
}
for my $row ( @rows ) {
	&subs::db_query('insert into appointments (app, timestamp, type) values (?, ?, ?)', @{$row});
}

# ---------------------------------------------------------------- all
my @all = &subs::usual_times_for('cluster_fixture');
is_deeply(\@all, [ [9, 5], [14, 50] ],
	'a twice-a-day habit yields two times; the future and pre-2000 20:00 rows are ignored');

# ---------------------------------------------------------------- a named day
my @monday = &subs::usual_times_for('cluster_fixture', kind => 'monday');
is_deeply(\@monday, [ [9, 5], [14, 50] ], 'a named day reads only its own rows');

# ---------------------------------------------------------------- weekdays
my @weekday = &subs::usual_times_for('cluster_fixture', kind => 'weekday');
is_deeply(\@weekday, [ [9, 5], [14, 50] ], 'weekdays keep the two daily peaks');

# ---------------------------------------------------------------- weekend
my @weekend = &subs::usual_times_for('cluster_fixture', kind => 'weekend');
is_deeply(\@weekend, [ [11, 15] ], 'the weekend has its own single peak');
my @saturday = &subs::usual_times_for('cluster_fixture', kind => 'saturday');
is_deeply(\@saturday, [ [11, 15] ], 'Saturday reads its own rows');

# ---------------------------------------------------------------- empty reads
my @future = &subs::usual_times_for('cluster_future_only');
is(scalar @future, 0, 'a future-only app has no habit');
my @none = &subs::usual_times_for('cluster_no_such_app');
is(scalar @none, 0, 'an app with no records has no habit');

done_testing();
