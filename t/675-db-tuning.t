# tests-for: lib/JawnOS/Domain/JawncodeTick.pm lib/JawnOS/Domain/Key.pm
# covers:    The daily PRAGMA optimize that rides the scheduler tick: the first
#            tick runs it and records __president/db_optimize_last, a second
#            tick within 24h skips it, one after 24h runs it again, and a
#            failing optimize is logged without failing the tick. Also pins the
#            app connection's own tuning (WAL, busy_timeout, synchronous
#            NORMAL, the desktop cache) so the SQLite CLI's own defaults are
#            never mistaken for the app's.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

# Load the real collaborators before the local *subs:: stubs below: a module
# loaded afterwards would install its own sub over the mock.
require JawnOS::Domain::Loader;
&subs::preload($_) for qw(
	jawncode_tick_tick jawncode_tick_due jawncode_tick_run
	db_query setting_grabber setting_setter rightNow
);

package FakeLog;
sub error {
	my ($self, $message) = @_;
	push @{ $self->{'errors'} }, $message;
	return 1;
}

package main;

my $NOW = 1_800_000_000_000;
my %settings;
my @queries;
my $DB_OK = 1;

{
	# A holder with a db is what the tick checks before it touches SQLite; the
	# connection itself is stubbed so no real statement runs in this block.
	local $gb::database_holder = { db => 1 };
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		return $settings{ $s->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($s) = @_;
		$settings{ $s->{'setting'} } = $s->{'value'};
		return { ok => 1, value => $s->{'value'} };
	};
	local *subs::rightNow = sub { $NOW };
	# The due/run pair is stubbed so the assertion is about the optimizer, not
	# about whether jawncode scheduling happens to be enabled on this box.
	local *subs::jawncode_tick_due = sub { 1 };
	local *subs::jawncode_tick_run = sub { 1 };
	local *subs::db_query = sub {
		my ($sql) = @_;
		push @queries, $sql;
		die "database is locked\n" unless $DB_OK;
		return 1;
	};
	local $subs::log = bless { errors => [] }, 'FakeLog';

	# First tick: no marker, so the optimize runs once.
	ok(subs::jawncode_tick_tick(), 'the first tick runs');
	is(scalar @queries, 1, 'PRAGMA optimize ran once');
	like($queries[0], qr/^\s*PRAGMA\s+optimize\s*;?\s*$/i, 'the statement is PRAGMA optimize');
	is($settings{'db_optimize_last'}, $NOW, 'the run time is recorded');

	# A tick inside the 24h window skips it.
	$NOW += 23 * 60 * 60_000;
	ok(subs::jawncode_tick_tick(), 'a tick within a day runs');
	is(scalar @queries, 1, 'PRAGMA optimize is skipped within 24h');

	# A tick after 24h runs it again and moves the marker.
	$NOW += 2 * 60 * 60_000;
	ok(subs::jawncode_tick_tick(), 'a tick after a day runs');
	is(scalar @queries, 2, 'PRAGMA optimize runs again after 24h');
	is($settings{'db_optimize_last'}, $NOW, 'the marker moves to the new run');

	# A failing optimize logs and does not fail the tick or advance the marker.
	my $before = $settings{'db_optimize_last'};
	@queries = ();
	$DB_OK = 0;
	$NOW += 24 * 60 * 60_000;
	ok(subs::jawncode_tick_tick(), 'a failing optimize does not fail the tick');
	is(scalar @queries, 1, 'the failed optimize was attempted');
	is($settings{'db_optimize_last'}, $before, 'a failure does not advance the marker');
	is(scalar @{ $subs::log->{'errors'} }, 1, 'the failure is logged');
	like($subs::log->{'errors'}[0], qr/db optimize failed: database is locked/,
		'the log names the failure');
}

# ---- the app's own connection, not the sqlite3 CLI's ----
# The CLI showed synchronous=2 and cache_size=-2000 in the report that started
# this task; those are the CLI's defaults on its own connection. The app dials
# with its own PRAGMAs (lib/JawnOS/Domain/Key.pm), so ask the connection itself.
my ($db) = &subs::database_grabber();
ok($db, 'the app opens its own connection');

my $mode = &subs::db_query('PRAGMA journal_mode;');
is(lc(($mode->hashes->[0] || {})->{'journal_mode'} // ''), 'wal', 'the app connection is in WAL mode');

my $busy = &subs::db_query('PRAGMA busy_timeout;');
# SQLite names this column `timeout`, not `busy_timeout`.
is(0 + (($busy->hashes->[0] || {})->{'timeout'} // 0), 15000, 'busy_timeout is 15s');

my $sync = &subs::db_query('PRAGMA synchronous;');
is(0 + (($sync->hashes->[0] || {})->{'synchronous'} // -1), 1, 'synchronous is NORMAL, not FULL');

my $cache = &subs::db_query('PRAGMA cache_size;');
is(0 + (($cache->hashes->[0] || {})->{'cache_size'} // 0), -8000, 'the desktop cache is 8MB');

done_testing();
