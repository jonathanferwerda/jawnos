# tests-for: lib/JawnOS/Manager/Part16.pm
# covers:    The inventory share wheel is fed by one shared pass over the
#            appointments instead of a walk per scope, and the panel fetches
#            only the appointment columns it reads. The wheel's shared pass
#            must return exactly what one walk per scope returned, and every
#            column the computations read must still be selected.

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

# The wheel's raw reading sums floats in row order; pin the seed so a measure
# hash's iteration order cannot move a sum between runs. A `perl -c` (the
# restart guard's check) must not re-exec into the whole suite: it only compiles,
# and on a machine without /tmp that run failed the guard.
BEGIN {
	if (!$^C && !$ENV{'INVENTORY_WHEEL_TEST_PINNED'}) {
		$ENV{'INVENTORY_WHEEL_TEST_PINNED'} = 1;
		$ENV{'PERL_HASH_SEED'} = '0';
		$ENV{'PERL_PERTURB_KEYS'} = '0';
		exec($^X, $0, @ARGV) or die "re-exec inventory wheel test: $!";
	}
}

my $root = repo_root();
require $root . '/lib/JawnOS/Manager/Part16.pm';

$gb::budget_modes = { duration => {}, occurences => {}, total => {}, quantity => {} };

our $NOW = 1800000000000;
our @SCOPES = qw(this last);
our $DBH;
our $DBFILE = File::Spec->catfile(File::Spec->tmpdir, "inventory-wheel-test-$$.db");
our @QUERIES;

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
	*subs::db_query = sub { push @QUERIES, $_[0]; return _db_query(@_) };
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
	*subs::price_formatter = sub { return defined $_[0] ? "$_[0]" : '' };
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
	# The columns the panel must select. The last four are extra real-table
	# columns the panel never reads, so a `select *` would drag them along.
	$DBH->do(q{CREATE TABLE appointments (
		uuid VARCHAR(255), app VARCHAR(50), model VARCHAR(50), type VARCHAR(25),
		timestamp VARCHAR(25), duration VARCHAR(25), total VARCHAR(25), amount VARCHAR(25),
		unit VARCHAR(25), quantity VARCHAR(25), measures LONGTEXT, server_time VARCHAR(25),
		source VARCHAR(50), notes LONGTEXT, data LONGTEXT, status VARCHAR(25), account VARCHAR(50))});
	return $DBH;
}

sub add_row {
	my ($uuid, $app, $timestamp, $duration, $measures, $server_time, %extra) = @_;
	$DBH->do(
		q{INSERT INTO appointments (uuid,app,model,type,timestamp,duration,total,amount,unit,quantity,measures,server_time,source,notes,data,status,account)
		  VALUES (?,?,'',?,?,?,?,?,?,?,?,?,?,?,?,?,?)},
		undef, $uuid, $app, ($extra{'type'} || 'stop'), $timestamp, $duration || 0,
		($extra{'total'} || 0), ($extra{'amount'} || 0), ($extra{'unit'} || ''),
		($extra{'quantity'} || 0), $measures || '', $server_time || $timestamp,
		($extra{'source'} || ''), 'a note', 'some data', 'open', 'acct');
}

sub clear_cache {
	%Manager::inventory_measure_series_cache = ();
	%Manager::inventory_measure_series_stats = ();
	$Manager::inventory_json1_ok = 1;
}

sub settings {
	my ($app, $display, $calc, %extra) = @_;
	my $s = {
		app_measures => '{}', s_display => $display, s_visual => 'historical',
		s_calc => $calc, s_lock => 'on', s_scope_count => scalar @SCOPES,
		s_movement => '["all"]', duration => '1h', unit => 'x',
	};
	$s->{$_} = $extra{$_} for keys %extra;
	return $s;
}

sub run_panel {
	my ($app, $display, $calc, $timestamp, %extra) = @_;
	my $c = FakeController->new({ app => $app, timestamp => $timestamp || $NOW });
	return Manager::inventory_details($c, settings($app, $display, $calc, %extra));
}

sub canonical {
	my $value = shift;
	return JSON::PP->new->canonical->allow_nonref->encode($value);
}

# ---------------------------------------------------------------------------
# The shared pass must return exactly the six separate walks' answers.

sub wheel_fixture {
	reset_db();
	my $t = $NOW;
	# programming: duration rows and a speed reading per row.
	add_row('p1', 'programming', $t - 100, 5000, '', $t - 100);
	add_row('p2', 'programming', $t - 200, 7000, '[{"speed":"60","ts":"' . ($t - 200) . '","uuid":"ps1"}]', $t - 200);
	add_row('p3', 'programming', $t - 3 * 3600000, 9000, '[{"speed":"40","ts":"' . ($t - 3 * 3600000) . '","uuid":"ps2"}]', $t - 3 * 3600000);
	# water: plain duration rows.
	add_row('w1', 'water', $t - 150, 2000, '', $t - 150);
	add_row('w2', 'water', $t - 2 * 86400000, 4000, '', $t - 2 * 86400000);
	# weather_station: a temperature and a humidity reading in each row, plus
	# a promoted measure row that the wheel must skip.
	add_row('s1', 'weather_station', $t - 120, 0,
		'[{"temperature":"10","humidity":"40","ts":"' . ($t - 120) . '","uuid":"sm1"},'
		. '{"temperature":"12","humidity":"50","ts":"' . ($t - 110) . '","uuid":"sm2"}]', $t - 120);
	add_row('s2', 'weather_station', $t - 7200000, 0,
		'[{"temperature":"-3","humidity":"80","ts":"' . ($t - 7200000) . '","uuid":"sm3"}]', $t - 7200000);
	add_row('s3', 'weather_station', $t - 200, 0, '', $t - 200, type => 'measure');
}

sub fast_series_for {
	my ($app, $display, $rows) = @_;
	my $info = Manager::inventory_measure_series($app, $display);
	return undef unless $info && $info->{'series'};
	my %fast;
	foreach my $r ( @{$rows} ) {
		next unless defined $r->{'uuid'} && length $r->{'uuid'};
		$fast{"$r"} = $info->{'series'}->{$r->{'uuid'}} if exists $info->{'series'}->{$r->{'uuid'}};
	}
	return \%fast;
}

subtest 'one shared wheel pass matches one walk per scope' => sub {
	wheel_fixture();
	for my $case (
		[ 'programming', 'occurences' ],
		[ 'programming', 'duration' ],
		[ 'programming', 'total' ],
		[ 'programming', 'speed' ],
		[ 'water', 'duration' ],
		[ 'water', 'occurences' ],
		[ 'weather_station', 'temperature' ],
		[ 'weather_station', 'humidity' ],
	) {
		my ($app, $display) = @$case;
		my $rows = _db_query(
			'select uuid, app, type, timestamp, duration, total, quantity, amount, unit, measures, server_time, source from appointments where app = ? or model = ? order by timestamp',
			$app, $app)->hashes;

		my @windows;
		foreach my $scope ( qw/minute hour day week month year/ ) {
			my ($bt, $tt) = Manager::father_time({ scope => $scope, ts => 'this', timestamp => $NOW });
			push @windows, [ $scope, $bt, $tt ];
		}

		# No out-of-band series: both paths decode the raw batch themselves.
		my %legacy;
		foreach my $w ( @windows ) {
			$legacy{$w->[0]} = Manager::inventory_allocation($rows, $display, $w->[0], $w->[1], $w->[2]);
		}
		my $shared = Manager::inventory_allocation($rows, $display, undef, undef, undef, undef, \@windows);
		is(canonical($shared), canonical(\%legacy), "$app/$display: shared pass equals six walks");

		# And with the extracted series out of band, as the panel passes it.
		clear_cache();
		my $fast = fast_series_for($app, $display, $rows);
		if ($fast) {
			my %legacy_fast;
			foreach my $w ( @windows ) {
				$legacy_fast{$w->[0]} = Manager::inventory_allocation($rows, $display, $w->[0], $w->[1], $w->[2], $fast);
			}
			my $shared_fast = Manager::inventory_allocation($rows, $display, undef, undef, undef, $fast, \@windows);
			is(canonical($shared_fast), canonical(\%legacy_fast), "$app/$display: shared pass equals six walks with a fast series");
		}
	}
};

subtest 'a single-window call is unchanged' => sub {
	my $start = 1767225600000;	# 2026-01-01 00:00 UTC
	my $end = $start + 7 * 86400000;
	my @appts = (
		{ timestamp => $start + 3600000, duration => 3600000 },
		{ timestamp => $start + 86400000, duration => 1800000 },
	);
	my $one = Manager::inventory_allocation(\@appts, 'duration', 'week', $start, $end);
	is($one->{'scope'}, 'week', 'the single call still names its scope');
	is($one->{'total'}, 5400000, 'the single call still totals the window');
	is(scalar @{$one->{'slices'}}, 2, 'the single call still slices the occupied days');
	ok(!$one->{'empty'}, 'the single call is not empty');
	my $unknown = Manager::inventory_allocation([], 'duration', 'fortnight', $start, $end);
	ok($unknown->{'empty'}, 'an unknown scope is still empty');
};

# ---------------------------------------------------------------------------
# The narrowed fetch still carries every column the panel reads.

subtest 'the fetch selects the columns the panel reads' => sub {
	reset_db();
	my $t = $NOW;
	add_row('f1', 'programming', $t - 1000, 5000, '', 111,
		total => 42, amount => 7, quantity => 3, unit => 'cm');
	add_row('f2', 'programming', $t - 2000, 6000, '', 222,
		total => 10, amount => 2, quantity => 4, unit => 'cm');
	# A future game record borrows no duration; a future plain record does.
	add_row('f3', 'programming', $t + 1000000, 999, '', 333,
		type => 'record', source => 'game');
	add_row('f4', 'programming', $t + 2000000, 999, '', 444,
		type => 'record');
	add_row('f5', 'weather_station', $t - 100, 0,
		'[{"temperature":"10","ts":"' . ($t - 100) . '","uuid":"fm1"}]', 555);

	@QUERIES = ();
	clear_cache();
	my $occ = run_panel('programming', 'occurences', 'sum');
	is($@, '', 'the occurrence panel renders');
	is($occ->{'total_occurences'}, 4, 'every fetched row is counted');
	is($occ->{'first_recorded'}->{'server_time'}, 111, 'the first row keeps its server_time');
	is($occ->{'last_recorded'}->{'server_time'}, 444, 'the last row keeps its server_time');
	# f1/f2 stop 5000/6000; f3 is a future game record (0); f4 a future record (1000).
	is($occ->{'total_duration'}, 12000, 'duration, source and the game rule all survive the narrowed fetch');

	my $sum = run_panel('programming', 'total', 'sum');
	is($sum->{'total'}->{'day'}->{'total'}, 52, 'the total column is selected');

	my $qty = run_panel('programming', 'quantity', 'sum');
	is($qty->{'total'}->{'day'}->{'quantity'}, 7, 'the quantity column is selected');

	# "amount" is an app measure, so the wheel adds the appointment's amount
	# column as well as any reading named amount.
	my $amt = run_panel('programming', 'amount', 'sum',
		undef, app_measures => '{"amount":{"unit":"$"}}');
	is($amt->{'allocation'}->{'day'}->{'total'}, 9, 'the amount column reaches the wheel');

	clear_cache();
	my $meas = run_panel('weather_station', 'temperature', 'sum');
	is($meas->{'this'}->{'day'}->{'temperature'}, 10, 'the measures batch is selected');
	cmp_ok($Manager::inventory_measure_series_stats{'fast_rows'}, '>', 0,
		'uuid is selected, so the extracted-series fast path engages');
	ok($meas->{'allocation'}->{'day'}->{'total'} > 0, 'the weather reading reaches the wheel');

	my @main = grep { /from appointments where app = \? or model = \? order by timestamp/ } @QUERIES;
	ok(scalar @main, 'the panel runs the main appointments query');
	unlike($main[0], qr/select\s+\*/i, 'the main query no longer selects every column');
	for my $column (qw(uuid app model type timestamp duration total quantity amount unit measures server_time source)) {
		like($main[0], qr/\b\Q$column\E\b/, "the main query selects $column");
	}
};

done_testing();
