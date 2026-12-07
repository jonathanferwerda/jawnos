# tests-for: lib/JawnOS/Manager/Part16.pm
# covers:    The inventory measure fast path pulls each display's readings out
#            of the measures batches with SQLite JSON1 once, aggregates them in
#            the existing window loop, and matches the decoder's full returner.
#            It falls back for shapes it cannot reproduce (a non-array batch,
#            a reading outside its parent's window, mixed value types) and its
#            per-worker series cache is invalidated by a write and reused when
#            only the moving windows change.

use strict;
use warnings;
use utf8;

no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JSON::PP ();
use DBI;
use RepoSource qw(repo_root);
use File::Spec ();

# The promote path leaves a decoded measure's hash iteration order in play, so
# pin the seed for a reproducible test run. Re-exec once before Test::More has
# printed anything; the child is the process that runs the plan. A `perl -c`
# (the restart guard's check) must not re-exec into the whole suite: it only
# compiles, and on a machine without /tmp that run failed the guard.
BEGIN {
	if (!$^C && !$ENV{'INVENTORY_MEASURE_TEST_PINNED'}) {
		$ENV{'INVENTORY_MEASURE_TEST_PINNED'} = 1;
		$ENV{'PERL_HASH_SEED'} = '0';
		$ENV{'PERL_PERTURB_KEYS'} = '0';
		exec($^X, $0, @ARGV) or die "re-exec inventory test: $!";
	}
}

my $root = repo_root();
require $root . '/lib/JawnOS/Manager/Part16.pm';

$gb::budget_modes = { duration => {}, occurences => {}, total => {}, quantity => {} };

our $NOW = 1800000000000;
our @SCOPES = qw(this last 2last 3last 4last);
our $DBH;
our $DBFILE = File::Spec->catfile(File::Spec->tmpdir, "inventory-measure-test-$$.db");

package FakeResult;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { my $self = shift; return [ map { { %{$_} } } @{$self->{'rows'}} ] }

package FakeController;
sub new { my ($class, $params) = @_; return bless { params => $params }, $class }
sub param { my ($self, $name) = @_; return $self->{'params'}->{$name} }
sub render_to_string { return '' }

package main;

sub _db_query {
	my ($sql, @params) = @_;
	my $rows = $DBH->selectall_arrayref($sql, { Slice => {} }, @params) || [];
	return FakeResult->new($rows);
}

{
	no warnings 'redefine';
	*subs::rightNow = sub { return $NOW };
	*subs::setting_setter = sub { };
	*subs::settings_grabber = sub { return {} };
	*subs::setting_grabber = sub { return undef };
	*subs::db_query = \&_db_query;
	*subs::format_name = sub { return defined $_[0] ? "$_[0]" : '' };
	*subs::unformat_name = sub { return defined $_[0] ? "$_[0]" : '' };
	*subs::time_scope_page = sub { return @SCOPES };
	*subs::duration_sayer = sub { return '1s' };
	*subs::time_abbrev_translator = sub { return 1000 };
	*subs::timespan_widener = sub { return defined $_[0] ? "$_[0]" : '' };
	*subs::cache_get = sub { return {} };
	*subs::cache_set = sub { };
	*subs::random_string_creator = sub { return 'random' };
	*subs::appt_header_printer = sub { };
	*subs::appointment_overlap = sub { return 0 };
	*Manager::father_time = sub {
		my $d = shift;
		my $base = defined $d->{'timestamp'} && $d->{'timestamp'} =~ /^[0-9]+$/ ? $d->{'timestamp'} : $NOW;
		my %unit = (minute => 60000, hour => 3600000, day => 86400000,
			week => 604800000, month => 2592000000, year => 31536000000);
		my $span = $unit{$d->{'scope'}} || 60000;
		my $ts = $d->{'ts'};
		return ($base - $span, $base) if $ts eq 'this';
		return ($base - 2 * $span, $base - $span) if $ts eq 'last';
		if ($ts =~ /^(\d+)last$/) { my $n = $1; return ($base - ($n + 1) * $span, $base - $n * $span) }
		if ($ts =~ /^(\d+)next$/) { my $n = $1; return ($base + ($n - 1) * $span, $base + $n * $span) }
		return ($base, $base + $span) if $ts eq 'next';
		return ($base - $span, $base);
	};
	*Manager::appointment_overlap = sub { return 0 };
	*Manager::budget_status_maker = sub { return $_[0] };
	*Manager::budget_calculator = sub {
		my $d = shift;
		return {
			expected => 1, actual => (($d->{'value'} || 0) / 1000), scope_name => $d->{'scope'},
			circumstance => $d->{'circumstance'}, is_scope => 'yes', colour => 'red',
			budgets => {}, status => 'budgeted',
		};
	};
	*Manager::allocation_duration_add = sub { };
	*Manager::formula_calculator = sub { return ('', 0, '', '') };
	*Websocket::send = sub { };
}

sub reset_db {
	unlink $DBFILE if -e $DBFILE;
	$DBH = DBI->connect("dbi:SQLite:dbname=$DBFILE", '', '', { RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$DBH->do(q{CREATE TABLE appointments (
		uuid VARCHAR(255), app VARCHAR(50), model VARCHAR(50), type VARCHAR(25),
		timestamp VARCHAR(25), duration VARCHAR(25), total VARCHAR(25), amount VARCHAR(25),
		unit VARCHAR(25), quantity VARCHAR(25), measures LONGTEXT, server_time VARCHAR(25), source VARCHAR(50))});
	return $DBH;
}

sub add_row {
	my ($uuid, $app, $timestamp, $duration, $measures, $server_time) = @_;
	$DBH->do(
		q{INSERT INTO appointments (uuid,app,model,type,timestamp,duration,total,unit,quantity,measures,server_time,source)
		  VALUES (?,?,'','stop',?,?,0,'',0,?,?,'')},
		undef, $uuid, $app, $timestamp, $duration || 0, $measures || '', $server_time || $timestamp);
}

sub clear_cache {
	%Manager::inventory_measure_series_cache = ();
	%Manager::inventory_measure_series_stats = ();
	$Manager::inventory_json1_ok = 1;
}

sub settings {
	my ($app, $display, $calc, %extra) = @_;
	my $am = '{"temperature":{"unit":"C"},"humidity":{"unit":"%"},"condition":{},"speed":{"unit":"km/h"}}';
	my $s = {
		app_measures => $am, s_display => $display, s_visual => 'historical',
		s_calc => $calc, s_lock => 'on', s_scope_count => scalar @SCOPES,
		s_movement => '["all"]', duration => '1h', unit => 'x', budget => '10/day',
	};
	$s->{$_} = $extra{$_} for keys %extra;
	return $s;
}

sub run_panel {
	my ($app, $display, $calc, $timestamp, %extra) = @_;
	my $c = FakeController->new({ app => $app, timestamp => $timestamp || $NOW });
	return Manager::inventory_details($c, settings($app, $display, $calc, %extra));
}

sub run_legacy {
	my ($app, $display, $calc, $timestamp, %extra) = @_;
	my $c = FakeController->new({ app => $app, timestamp => $timestamp || $NOW });
	my $returner;
	{
		no warnings 'redefine';
		local *Manager::inventory_measure_series = sub { return undef };
		$returner = Manager::inventory_details($c, settings($app, $display, $calc, %extra));
	}
	return $returner;
}

sub canonical {
	my $returner = shift;
	my $copy = {};
	%{$copy} = %{$returner};
	delete $copy->{'content'};
	delete $copy->{'evaluation'};
	return JSON::PP->new->canonical->allow_nonref->encode($copy);
}

# A small weather fixture: a row whose other readings must not count, a null
# reading (the decoder falls back to the whole batch), a zero reading, a
# reading outside its parent's window (the promote path), and a batch with two
# temperature readings.
sub weather_fixture {
	reset_db();
	my $t = $NOW;
	add_row('w1', 'weather_station', $t - 100, 0,
		'[{"temperature":"10","humidity":"40","ts":"' . ($t - 100) . '","uuid":"m1"},'
		. '{"humidity":"50","condition":"clear","ts":"' . ($t - 90) . '","uuid":"m2"}]');
	add_row('w2', 'weather_station', $t - 200, 0,
		'[{"temperature":null,"ts":"' . ($t - 200) . '","uuid":"m3"},'
		. '{"temperature":"12","ts":"' . ($t - 190) . '","uuid":"m4"}]');
	add_row('w3', 'weather_station', $t - 300, 0,
		'[{"temperature":"0","ts":"' . ($t - 300) . '","uuid":"m5"}]');
	add_row('w4', 'weather_station', $t - 400, 0,
		'[{"temperature":"7","ts":"' . ($t - 120000) . '","uuid":"m6"}]');
	add_row('w5', 'weather_station', $t - 500, 0,
		'[{"temperature":"-3","condition":"clear","ts":"' . ($t - 500) . '","uuid":"m7"}]');
	add_row('w6', 'weather_station', $t - 600, 0,
		'[{"temperature":"4","ts":"' . ($t - 600) . '","uuid":"m8"},'
		. '{"temperature":"9","ts":"' . ($t - 900000) . '","uuid":"m9"}]');
	# An empty reading matches the decoder's deleted ts key, which adds the ts
	# keys to the bucket in that row's walk; the row must go back to the decoder.
	add_row('w7', 'weather_station', $t - 50, 0,
		'[{"temperature":"","ts":"' . ($t - 50) . '","uuid":"m10"}]');
	add_row('p1', 'water', $t - 700, 1000, '');
	add_row('p2', 'water', $t - 800, 2000, '');
	add_row('pr1', 'programming', $t - 120, 0,
		'[{"speed":"60","ts":"' . ($t - 120) . '","uuid":"pm1"}]');
	add_row('pr2', 'programming', $t - 220, 0,
		'[{"speed":"40","ts":"' . ($t - 220) . '","uuid":"pm2"}]');
	add_row('wa1', 'water', $t - 130, 0,
		'[{"speed":"3","ts":"' . ($t - 130) . '","uuid":"wm1"}]');
}

subtest 'the fast path matches the decoder across apps, displays and calcs' => sub {
	weather_fixture();
	for my $case (
		[ 'weather_station', 'temperature', 'average' ],
		[ 'weather_station', 'temperature', 'high' ],
		[ 'weather_station', 'temperature', 'low' ],
		[ 'weather_station', 'temperature', 'sum' ],
		[ 'weather_station', 'humidity', 'average' ],
		[ 'weather_station', 'humidity', 'high' ],
		[ 'programming', 'speed', 'sum' ],
		[ 'programming', 'speed', 'high' ],
		[ 'water', 'speed', 'average' ],
		[ 'water', 'occurences', 'sum' ],
		[ 'water', 'duration', 'sum' ],
	) {
		my ($app, $display, $calc) = @$case;
		clear_cache();
		my $fast = run_panel($app, $display, $calc);
		my $fast_stats = { %Manager::inventory_measure_series_stats };
		clear_cache();
		my $legacy = run_legacy($app, $display, $calc);
		is(canonical($fast), canonical($legacy), "$app/$display/$calc returner is identical");
		if ($display =~ /temperature|humidity/ && $app eq 'weather_station') {
			cmp_ok($fast_stats->{'fast_rows'}, '>', 0, "$display/$calc uses the fast path on some rows")
				or diag "stats: " . join(' ', map { "$_=$fast_stats->{$_}" } sort keys %$fast_stats);
			if ($display eq 'temperature') {
				cmp_ok($fast_stats->{'fallback_rows'}, '>', 0, "$display/$calc falls back for the promote rows");
			}
			else {
				ok(!$fast_stats->{'fallback_rows'}, "$display/$calc has no out-of-window reading to promote");
			}
		}
	}
};

	subtest 'a numeric reading stays numeric and a mixed display falls back for high/low' => sub {
		reset_db();
		add_row('n1', 'numeric_ws', $NOW - 100, 0,
			'[{"temperature":20,"ts":"' . ($NOW - 100) . '","uuid":"nm1"}]');
		add_row('n2', 'numeric_ws', $NOW - 200, 0,
			'[{"temperature":5,"ts":"' . ($NOW - 200) . '","uuid":"nm2"}]');
		for my $calc (qw(average high low sum)) {
			clear_cache();
			my $fast = run_panel('numeric_ws', 'temperature', $calc);
			my $stats = { %Manager::inventory_measure_series_stats };
			clear_cache();
			my $legacy = run_legacy('numeric_ws', 'temperature', $calc);
			is(canonical($fast), canonical($legacy), "numeric $calc matches the decoder");
			cmp_ok($stats->{'fast_rows'}, '>', 0, "numeric $calc takes the fast path");
		}
		# The same display with one text and one numeric reading.
		reset_db();
		add_row('x1', 'mixed_ws', $NOW - 100, 0,
			'[{"temperature":"10","ts":"' . ($NOW - 100) . '","uuid":"xm1"}]');
		add_row('x2', 'mixed_ws', $NOW - 200, 0,
			'[{"temperature":20,"ts":"' . ($NOW - 200) . '","uuid":"xm2"}]');
		clear_cache();
		my $high = run_panel('mixed_ws', 'temperature', 'high');
		my $high_stats = { %Manager::inventory_measure_series_stats };
		clear_cache();
		my $high_legacy = run_legacy('mixed_ws', 'temperature', 'high');
		is(canonical($high), canonical($high_legacy), 'mixed high matches the decoder');
		ok(!$high_stats->{'fast_rows'}, 'mixed high leaves the scalar type to the decoder');
		clear_cache();
		my $avg = run_panel('mixed_ws', 'temperature', 'average');
		my $avg_stats = { %Manager::inventory_measure_series_stats };
		clear_cache();
		my $avg_legacy = run_legacy('mixed_ws', 'temperature', 'average');
		is(canonical($avg), canonical($avg_legacy), 'mixed average matches the decoder');
		cmp_ok($avg_stats->{'fast_rows'}, '>', 0, 'mixed average still takes the fast path');
	};

	subtest 'a batch that is not a JSON array falls back for the request' => sub {
	weather_fixture();
	add_row('bad1', 'weather_station', $NOW - 70, 0, '{"temperature":"3"}');
	add_row('bad2', 'weather_station', $NOW - 60, 0, 'not json at all');
	clear_cache();
	my $fast = run_panel('weather_station', 'temperature', 'average');
	my $stats = { %Manager::inventory_measure_series_stats };
	is($stats->{'fast_rows'}, undef, 'no row takes the fast path when a batch is not an array');
	clear_cache();
	my $legacy = run_legacy('weather_station', 'temperature', 'average');
	is(canonical($fast), canonical($legacy), 'the fallback returner is the decoder returner');
};

subtest 'a second request with the same data hits the series cache' => sub {
	weather_fixture();
	clear_cache();
	my $first = run_panel('weather_station', 'temperature', 'average');
	my $after_first = { %Manager::inventory_measure_series_stats };
	my $second = run_panel('weather_station', 'temperature', 'average');
	my $after_second = { %Manager::inventory_measure_series_stats };
	is($after_first->{'misses'}, 1, 'the first request extracts the series once');
	is($after_first->{'hits'}, undef, 'no hit on the first request');
	is($after_second->{'hits'}, 1, 'the second request hits the series cache');
	cmp_ok($after_second->{'misses'}, '<=', 1, 'the second request does not extract again');
	is(canonical($second), canonical($first), 'the cached series returns the same panel');
};

subtest 'a new row in a historical period invalidates and updates that period' => sub {
	reset_db();
	my $t = $NOW;
	add_row('h1', 'history_ws', $t - int(3.5 * 86400000), 0,
		'[{"temperature":"5","ts":"' . ($t - int(3.5 * 86400000)) . '","uuid":"hm1"}]');
	add_row('h2', 'history_ws', $t - int(2.5 * 86400000), 0,
		'[{"temperature":"6","ts":"' . ($t - int(2.5 * 86400000)) . '","uuid":"hm2"}]');
	clear_cache();
	my $before = run_panel('history_ws', 'temperature', 'average');
	my $before_stats = { %Manager::inventory_measure_series_stats };
	my $before_bucket = $before->{'3last'}->{'day'};
	is($before_bucket->{'temperature'}, '5.00', 'the historical period starts at its only reading');
	is($before_bucket->{'temperature_occurences'}, 1, 'one reading is counted');
	is($before_stats->{'misses'}, 1, 'the first request extracted');
	# A write into the same historical day: its bucket must change, not go stale.
	add_row('h3', 'history_ws', $t - int(3.6 * 86400000), 0,
		'[{"temperature":"9","ts":"' . ($t - int(3.6 * 86400000)) . '","uuid":"hm3"}]');
	my $after = run_panel('history_ws', 'temperature', 'average');
	my $after_stats = { %Manager::inventory_measure_series_stats };
	my $after_bucket = $after->{'3last'}->{'day'};
	is($after_stats->{'misses'}, 2, 'the write makes the series cache miss');
	is($after_stats->{'hits'}, undef, 'no stale hit');
	is($after_bucket->{'temperature'}, '7.00', 'the historical bucket now averages both readings');
	is($after_bucket->{'temperature_occurences'}, 2, 'both readings are counted');
};

subtest 'a day boundary moves the windows while the series is reused' => sub {
	reset_db();
	my $t = $NOW;
	add_row('b1', 'boundary_ws', $t - 100, 0,
		'[{"temperature":"8","ts":"' . ($t - 100) . '","uuid":"bm1"}]');
	clear_cache();
	my $today = run_panel('boundary_ws', 'temperature', 'average', $t);
	my $today_stats = { %Manager::inventory_measure_series_stats };
	ok($today->{'this'}->{'day'}, 'the row is in this day');
	is($today->{'this'}->{'day'}->{'temperature'}, '8.00', 'with its reading');
	ok(!$today->{'last'}->{'day'}, 'and not in last day');
	my $tomorrow = run_panel('boundary_ws', 'temperature', 'average', $t + 86400000);
	my $tomorrow_stats = { %Manager::inventory_measure_series_stats };
	is($tomorrow_stats->{'hits'}, 1, 'the next day reuses the extracted series');
	cmp_ok($tomorrow_stats->{'misses'}, '<=', 1, 'no re-extraction at the boundary');
	ok(!$tomorrow->{'this'}->{'day'}, 'the row is no longer in this day');
	ok($tomorrow->{'last'}->{'day'}, 'it is in last day');
	is($tomorrow->{'last'}->{'day'}->{'temperature'}, '8.00', 'with the same reading');
};

subtest 'the per-worker cache is bounded' => sub {
	reset_db();
	add_row('c1', 'bound_ws', $NOW - 100, 0,
		'[{"temperature":"1","ts":"' . ($NOW - 100) . '","uuid":"cm1"}]');
	clear_cache();
	Manager::inventory_measure_series('bound_ws', "measure$_") for 1 .. 12;
	cmp_ok(scalar keys %Manager::inventory_measure_series_cache, '<=', 8, 'the cache keeps at most eight series');
};

subtest 'JSON1 unavailable falls back to the decoder' => sub {
	weather_fixture();
	clear_cache();
	$Manager::inventory_json1_ok = 0;
	my $fast = run_panel('weather_station', 'temperature', 'average');
	my $stats = { %Manager::inventory_measure_series_stats };
	is($stats->{'fast_rows'}, undef, 'no fast rows without JSON1');
	clear_cache();
	my $legacy = run_legacy('weather_station', 'temperature', 'average');
	is(canonical($fast), canonical($legacy), 'the decoder returner is unchanged');
};

# One row carrying $n readings spread across this minute, this hour, this day
# and older days, so most of them sit outside the parent's candidate windows and
# the decoder promotes each to its own row. Values cycle through zero and the
# 10..16 range; every reading has a uuid and a ts.
sub span_readings {
	my ($t, $n) = @_;
	my @r;
	for my $i (0 .. $n - 1) {
		my $b = $i % 10;
		my $off = $b < 1 ? (($i * 137) % 50_000)
			: $b < 3 ? 60_000 + (($i * 997) % 50) * 60_000
			: $b < 6 ? 3_600_000 + (($i * 31) % 20) * 3_600_000
			: 86_400_000 + (($i * 7) % 80) * 86_400_000;
		my $v = ($i % 11 == 0) ? 0 : 10 + ($i % 7);
		push @r, '{"temperature":"' . $v . '","ts":"' . ($t - $off) . '","uuid":"sr' . $i . '"}';
	}
	return '[' . join(',', @r) . ']';
}

subtest 'a single row whose readings span many windows matches the decoder' => sub {
	reset_db();
	add_row('span1', 'span_ws', $NOW - 1000, 0, span_readings($NOW - 1000, 400));
	for my $calc (qw(average sum high low)) {
		clear_cache();
		my $fast = run_panel('span_ws', 'temperature', $calc);
		my $stats = { %Manager::inventory_measure_series_stats };
		clear_cache();
		my $legacy = run_legacy('span_ws', 'temperature', $calc);
		is(canonical($fast), canonical($legacy), "single-row span $calc matches the decoder");
		cmp_ok($stats->{'emulated_rows'}, '>', 0, "$calc emulates the promoted readings");
		cmp_ok($stats->{'promoted_readings'}, '>', 0, "$calc aggregated the promoted readings");
	}
};

subtest 'the promoted readings are decoded measure rows with a moved timestamp' => sub {
	reset_db();
	add_row('span1', 'span_ws', $NOW - 1000, 0, span_readings($NOW - 1000, 120));
	clear_cache();
	my $returner = run_panel('span_ws', 'temperature', 'average');
	my $last = $returner->{'last_seen'};
	is($last->{'type'}, 'measure', 'the last promoted reading is its own measure row');
	is(ref $last->{'measures'}, 'ARRAY', 'its measures already ride as a decoded array, not a re-parsed string');
	my $reading = $last->{'measures'}->[0];
	ok(defined $reading->{'temperature'}, 'the reading keeps its display value');
	ok(defined $reading->{'timestamp'} && !defined $reading->{'ts'}, 'the decoder moved ts to timestamp');
	cmp_ok($returner->{'total_occurences'}, '>', 1, 'the promoted readings add occurrences');
};

subtest 'a single row with a zero, text, a null and an empty reading matches the decoder' => sub {
	reset_db();
	my $t = $NOW;
	add_row('odd1', 'odd_ws', $t - 1000, 0, '[' . join(',',
		'{"temperature":"10","ts":"' . ($t - 100) . '","uuid":"o1"}',
		'{"temperature":"0","ts":"' . ($t - 200) . '","uuid":"o2"}',
		'{"temperature":"12.5","ts":"' . ($t - 300) . '","uuid":"o3"}',
		'{"temperature":"7","ts":"' . ($t - 120000) . '","uuid":"o4"}',
		'{"temperature":"-3","ts":"' . ($t - 4000000) . '","uuid":"o5"}',
		'{"temperature":"9","ts":"' . ($t - 90000000) . '","uuid":"o6"}',
		'{"temperature":null,"ts":"' . ($t - 350) . '","uuid":"o7"}',
		'{"temperature":"","ts":"' . ($t - 120) . '","uuid":"o8"}',
		'{"condition":"clear","ts":"' . ($t - 100) . '","uuid":"o9"}',
	) . ']');
	for my $calc (qw(average high low sum)) {
		clear_cache();
		my $fast = run_panel('odd_ws', 'temperature', $calc);
		clear_cache();
		my $legacy = run_legacy('odd_ws', 'temperature', $calc);
		is(canonical($fast), canonical($legacy), "odd single-row $calc matches the decoder");
	}
};

subtest 'a few rows with promotions across row boundaries match the decoder' => sub {
	reset_db();
	my $t = $NOW;
	add_row('g1', 'few_ws', $t - 1000, 0, '[' . join(',',
		'{"temperature":"10","ts":"' . ($t - 1000) . '","uuid":"g1a"}',
		'{"temperature":"11","ts":"' . ($t - 90000) . '","uuid":"g1b"}',
		'{"temperature":"12","ts":"' . ($t - 9000000) . '","uuid":"g1c"}',
	) . ']');
	add_row('g2', 'few_ws', $t - 50000, 0, '[' . join(',',
		'{"temperature":"20","ts":"' . ($t - 50000) . '","uuid":"g2a"}',
		'{"temperature":"21","ts":"' . ($t - 5000000) . '","uuid":"g2b"}',
	) . ']');
	add_row('g3', 'few_ws', $t - 400, 0, '');
	for my $calc (qw(average high low sum)) {
		clear_cache();
		my $fast = run_panel('few_ws', 'temperature', $calc);
		clear_cache();
		my $legacy = run_legacy('few_ws', 'temperature', $calc);
		is(canonical($fast), canonical($legacy), "few-row $calc matches the decoder");
	}
};

subtest 'the promotion emulation matches the decoder on edge readings' => sub {
	reset_db();
	my $t = $NOW;
	add_row('edge1', 'edge_ws', $t - 1000, 0, '[' . join(',',
		'{"temperature":"10","humidity":"40","ts":"' . ($t - 1000) . '","uuid":"e1"}',
		'{"temperature":"0","ts":"' . ($t - 2000) . '","uuid":"e2"}',
		'{"temperature":"12.5","ts":"' . ($t - 1800000) . '","uuid":"e3"}',
		'{"temperature":"-3","ts":"' . ($t - 7200000) . '","uuid":"e4"}',
		'{"temperature":"9","ts":"' . ($t - 3 * 86400000) . '","uuid":"e5"}',
		'{"temperature":"7","ts":"' . ($t - 120) . '","uuid":"dupA"}',
		'{"temperature":"8","ts":"' . ($t - 120) . '","uuid":"dupB"}',
		'{"temperature":"14","ts":"' . ($t - 130000) . '","uuid":"same"}',
		'{"temperature":"15","ts":"' . ($t - 260000) . '","uuid":"same"}',
		'{"humidity":"55","condition":"clear","ts":"' . ($t - 1500) . '","uuid":"n1"}',
	) . ']');
	for my $calc (qw(average sum high low)) {
		clear_cache();
		my $fast = run_panel('edge_ws', 'temperature', $calc);
		my $stats = { %Manager::inventory_measure_series_stats };
		clear_cache();
		my $legacy = run_legacy('edge_ws', 'temperature', $calc);
		is(canonical($fast), canonical($legacy), "edge $calc matches the decoder");
		cmp_ok($stats->{'emulated_rows'}, '>', 0, "edge $calc is emulated");
	}
};

subtest 'the promotion emulation matches on text and mixed readings' => sub {
	reset_db();
	my $t = $NOW;
	add_row('txt1', 'text_ws', $t - 1000, 0, '[' . join(',',
		'{"condition":"sunny","ts":"' . ($t - 1000) . '","uuid":"t1"}',
		'{"condition":"rain","ts":"' . ($t - 1800000) . '","uuid":"t2"}',
		'{"condition":"cloud","ts":"' . ($t - 7200000) . '","uuid":"t3"}',
		'{"condition":"snow","ts":"' . ($t - 3 * 86400000) . '","uuid":"t4"}',
	) . ']');
	for my $calc (qw(average sum high low)) {
		clear_cache();
		my $fast = run_panel('text_ws', 'condition', $calc);
		clear_cache();
		my $legacy = run_legacy('text_ws', 'condition', $calc);
		is(canonical($fast), canonical($legacy), "text $calc matches the decoder");
	}
	reset_db();
	add_row('mix1', 'mix_ws', $t - 1000, 0, '[' . join(',',
		'{"temperature":"10","ts":"' . ($t - 1000) . '","uuid":"m1"}',
		'{"temperature":20,"ts":"' . ($t - 1800000) . '","uuid":"m2"}',
		'{"temperature":"12","ts":"' . ($t - 7200000) . '","uuid":"m3"}',
		'{"temperature":5,"ts":"' . ($t - 3 * 86400000) . '","uuid":"m4"}',
	) . ']');
	for my $calc (qw(average sum)) {
		clear_cache();
		my $fast = run_panel('mix_ws', 'temperature', $calc);
		my $stats = { %Manager::inventory_measure_series_stats };
		clear_cache();
		my $legacy = run_legacy('mix_ws', 'temperature', $calc);
		is(canonical($fast), canonical($legacy), "mixed $calc matches the decoder");
		cmp_ok($stats->{'emulated_rows'}, '>', 0, "mixed $calc is emulated");
	}
	for my $calc (qw(high low)) {
		clear_cache();
		my $fast = run_panel('mix_ws', 'temperature', $calc);
		my $stats = { %Manager::inventory_measure_series_stats };
		clear_cache();
		my $legacy = run_legacy('mix_ws', 'temperature', $calc);
		is(canonical($fast), canonical($legacy), "mixed $calc matches the decoder");
		ok(!$stats->{'emulated_rows'}, "mixed $calc leaves the scalar type to the decoder");
	}
};

$DBH->disconnect if $DBH;
unlink $DBFILE if -e $DBFILE;

done_testing();
