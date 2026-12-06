# tests-for: lib/JawnOS/Manager/Part16.pm
# covers:    The inventory panel reads the budget once per bucket, not once per
#            occurrence, and a row is matched only to the windows that can hold
#            it (the tiled this/last windows and any stacked next window),
#            and a row's other readings are not decoded for the displayed one.

use strict;
use warnings;
use utf8;

no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use RepoSource qw(repo_root);

my $root = repo_root();
require $root . '/lib/JawnOS/Manager/Part16.pm';

$gb::budget_modes = {
	duration => {}, occurences => {}, total => {}, quantity => {},
};

package FakeResult;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { my $self = shift; return [ map { { %{$_} } } @{$self->{'rows'}} ] }

package FakeController;
sub new { my ($class, $params) = @_; return bless { params => $params }, $class }
sub param { my ($self, $name) = @_; return $self->{'params'}->{$name} }
sub render_to_string { return '' }

package main;

my $now = 1800000000000;
our @rows;
our @scopes = ('this', 'last');
our $budget_calls = 0;
our $budget_stub;

{
	no warnings 'redefine';
	*subs::rightNow = sub { return $now };
	*subs::setting_setter = sub { };
	*subs::settings_grabber = sub { return {} };
	*subs::setting_grabber = sub { return undef };
	*subs::db_query = sub { return FakeResult->new(\@rows) };
	*subs::format_name = sub { return defined $_[0] ? "$_[0]" : '' };
	*subs::unformat_name = sub { return defined $_[0] ? "$_[0]" : '' };
	*subs::time_scope_page = sub { return @scopes };
	*subs::duration_sayer = sub { return '1s' };
	*subs::time_abbrev_translator = sub { return 1000 };
	*subs::timespan_widener = sub { return defined $_[0] ? "$_[0]" : '' };
	*subs::cache_get = sub { return {} };
	*subs::cache_set = sub { };
	*subs::random_string_creator = sub { return 'random' };
	*subs::appt_header_printer = sub { };
	*subs::appointment_overlap = sub { return 0 };
	*Manager::father_time = sub {
		my $data = shift;
		return ($now - 2000000000, $now - 1000000000) if $data->{'ts'} eq 'last';
		return ($now - 1000000000, $now + 1000000000) if $data->{'ts'} eq 'this';
		return ($now + 1000000000, $now + 2000000000) if $data->{'ts'} eq 'next';
		return ($now, $now + 2000000000) if $data->{'ts'} eq '2next';
		return ($now - 1000000000, $now + 1000000000);
	};
	*Manager::appointment_overlap = sub { return 0 };
	*Manager::budget_status_maker = sub { return $_[0] };
	*Manager::budget_calculator = sub {
		my $data = shift;
		$budget_calls++;
		return $budget_stub->($data) if $budget_stub;
		return {
			expected => 1,
			actual => (($data->{'value'} || 0) / 1000),
			scope_name => $data->{'scope'},
			circumstance => $data->{'circumstance'},
			is_scope => 'yes',
			colour => 'red',
			budgets => { occurences => $data->{'budget'} },
			status => 'budgeted',
		};
	};
	*Manager::allocation_duration_add = sub { };
	*Manager::formula_calculator = sub { return ('', 0, '', '') };
	*Websocket::send = sub { };
}

sub row {
	my ($at, $uuid) = @_;
	return {
		app => 'programming', type => 'stop', timestamp => $at, duration => 1000,
		total => 0, unit => '', quantity => 0, measures => '', uuid => $uuid,
		server_time => $at,
	};
}

sub settings {
	return {
		app_measures => '{}', s_display => 'occurences', s_visual => 'historical',
		s_calc => 'sum', s_lock => 'on', s_scope_count => 2, s_movement => '["all"]',
		duration => '1h', unit => 'x', budget => '10/day',
	};
}

subtest 'the budget is read once per bucket, not once per occurrence' => sub {
	@scopes = ('this', 'last');
	@rows = (
		row($now - 100, 'a1'), row($now - 200, 'a2'), row($now - 300, 'a3'),
		row($now - 1500000000, 'b1'), row($now - 1400000000, 'b2'),
	);
	$budget_calls = 0;
	my $c = FakeController->new({ app => 'programming', timestamp => $now });
	my $returner = eval { Manager::inventory_details($c, settings()) };
	is($@, '', 'the panel renders');

	is($returner->{'total_occurences'}, 5, 'every row is counted');
	is($returner->{'this'}->{'day'}->{'occurences'}, 3, 'the three this-window rows land in this day');
	is($returner->{'last'}->{'day'}->{'occurences'}, 2, 'the two last-window rows land in last day');

	# six lengths, two occupied buckets each: twelve readings. One per
	# occurrence would be thirty.
	is($budget_calls, 12, 'the budget is read once for each non-empty bucket');

	my $status = $returner->{'budget_status'}->{'day'}->{'occurences'};
	cmp_ok(abs($status->{'expected'} - 5), '<', 1e-9, 'the expected reading keeps one unit per row');
	cmp_ok(abs($status->{'actual'} - 0.009), '<', 1e-9, 'the actual reading is the summed running value over the window');
};

subtest 'a future row reaches every stacked next window it belongs to' => sub {
	@scopes = ('this', 'next', '2next');
	@rows = ( row($now + 1500000000, 'f1') );
	$budget_calls = 0;
	my $s = settings();
	delete $s->{'budget'};
	my $c = FakeController->new({ app => 'programming', timestamp => $now });
	my $returner = eval { Manager::inventory_details($c, $s) };
	is($@, '', 'the panel renders');

	is($returner->{'next'}->{'day'}->{'occurences'}, 1, 'the row is in next');
	is($returner->{'2next'}->{'day'}->{'occurences'}, 1, 'and in 2next, which stacks over it');
	is($budget_calls, 0, 'no budget is read when none is set');
};

subtest 'a row outside every window is still counted but lands in none' => sub {
	@scopes = ('this', 'last');
	@rows = ( row($now + 3000000000, 'x1') );
	my $s = settings();
	delete $s->{'budget'};
	my $c = FakeController->new({ app => 'programming', timestamp => $now });
	my $returner = eval { Manager::inventory_details($c, $s) };
	is($@, '', 'the panel renders');
	is($returner->{'total_occurences'}, 1, 'the row is still counted');
	ok(!$returner->{'this'}, 'it does not land in this');
	ok(!$returner->{'last'}, 'it does not land in last');
};

subtest 'a row carries many readings but only the displayed one is counted' => sub {
	@scopes = ('this');
	@rows = ({
		app => 'weather_station', type => 'stop', timestamp => $now - 100, duration => 0,
		total => 0, unit => '', quantity => 0, uuid => 'w1', server_time => $now - 100,
		measures => '[{"temperature":10,"humidity":40,"ts":' . ($now - 100) . ',"uuid":"m1"},'
			. '{"humidity":50,"temperature":null,"ts":' . ($now - 90) . ',"uuid":"m2"}]',
	});
	$budget_calls = 0;
	my $s = settings();
	$s->{'s_display'} = 'temperature';
	$s->{'s_calc'} = 'average';
	$s->{'app_measures'} = '{"temperature":{"unit":"C"},"humidity":{"unit":"%"}}';
	delete $s->{'budget'};
	my $c = FakeController->new({ app => 'weather_station', timestamp => $now });
	my $returner = eval { Manager::inventory_details($c, $s) };
	is($@, '', 'the panel renders');
	my $bucket = $returner->{'this'}->{'day'};
	is($bucket->{'temperature'}, '10.00', 'the displayed reading comes from its own object');
	is($bucket->{'temperature_occurences'}, 1, 'only objects carrying the display are counted');
	ok(!defined $bucket->{'humidity_occurences'}, 'an object without the display does not leak another measure');
};

done_testing();
