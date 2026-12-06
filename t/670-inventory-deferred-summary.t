# tests-for: lib/JawnOS/Manager/Part16.pm
# covers:    The inventory panel reads a bucket's formatted_duration and an
#            occurrence display's average once, from the value each bucket/scope
#            ended on, instead of re-formatting a fresh running total for every
#            row that lands in it. The final values are unchanged.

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
our $duration_calls = 0;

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
	# One record per call, so the test can prove a bucket's summary is read once
	# rather than for every row that moved its running total.
	*subs::duration_sayer = sub { $duration_calls++; return 'D' . (defined $_[0] ? $_[0] : '') };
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
	*Manager::appointment_overlap = sub {
		my ($a, $start, $end) = @_;
		my $from = ($a->{'timestamp'} || 0) + 0;
		my $to = $from + abs($a->{'duration'} || 0);
		my $lo = $from > $start ? $from : $start;
		my $hi = $to < $end ? $to : $end;
		return $hi > $lo ? $hi - $lo : 0;
	};
	*Manager::budget_status_maker = sub { return $_[0] };
	*Manager::budget_calculator = sub { return {} };
	*Manager::allocation_duration_add = sub { };
	*Manager::formula_calculator = sub { return ('', 0, '', '') };
	*Websocket::send = sub { };
}

sub row {
	my ($at, $uuid, $duration) = @_;
	return {
		app => 'programming', type => 'stop', timestamp => $at,
		duration => defined $duration ? $duration : 1000,
		total => 0, unit => '', quantity => 0, measures => '', uuid => $uuid,
		server_time => $at,
	};
}

sub settings {
	return {
		app_measures => '{}', s_display => 'occurences', s_visual => 'historical',
		s_calc => 'sum', s_lock => 'on', s_scope_count => 2, s_movement => '["all"]',
		duration => '1h', unit => 'x',
	};
}

subtest 'formatted_duration is read from the bucket final value, once per bucket' => sub {
	@scopes = ('this', 'last');
	# Fifteen rows in this and fifteen in last, each one longer than the last, so
	# every row produces a brand-new running total. The old per-row formatting
	# called duration_sayer for every one of them; the deferred pass calls it for
	# the final total only.
	@rows = ();
	for my $i (0 .. 14) {
		push @rows, row($now - 100 - $i, "t$i", 1000 * ($i + 1));
		push @rows, row($now - 1500000000 - $i, "l$i", 1000 * ($i + 1));
	}
	$duration_calls = 0;
	my $s = settings();
	$s->{'s_display'} = 'duration';
	delete $s->{'budget'};
	my $c = FakeController->new({ app => 'programming', timestamp => $now });
	my $returner = eval { Manager::inventory_details($c, $s) };
	is($@, '', 'the panel renders');

	# this total = sum(1000..15000) ms = 120000 ms -> 120 s; last the same
	my $this_bucket = $returner->{'this'}->{'day'};
	is($this_bucket->{'formatted_duration'}, 'D120', 'this bucket is formatted from the total it ended on');
	my $last_bucket = $returner->{'last'}->{'day'};
	is($last_bucket->{'formatted_duration'}, 'D120', 'last bucket is formatted from the total it ended on');

	# Six lengths each hold a this bucket and a last bucket (twelve non-empty
	# buckets), and both end on the same total, so the value cache means a single
	# look-up. The old per-row loop asked for a new running total every time.
	cmp_ok($duration_calls, '<=', 2, "duration_sayer is read once for the final total, not per row ($duration_calls calls)");
	cmp_ok($duration_calls, '<', 30, 'a new running total is no longer re-formatted for every row');
};

subtest 'an occurrence average is written once from the scope total' => sub {
	@scopes = ('this', 'last');
	@rows = (
		row($now - 100, 'a1'), row($now - 200, 'a2'), row($now - 300, 'a3'),
		row($now - 1500000000, 'b1'), row($now - 1400000000, 'b2'),
	);
	my $s = settings();
	$s->{'s_display'} = 'occurences';
	delete $s->{'budget'};
	my $c = FakeController->new({ app => 'programming', timestamp => $now });
	my $returner = eval { Manager::inventory_details($c, $s) };
	is($@, '', 'the panel renders');

	# The total is every occurrence in the scope (three in this, two in last) and
	# the denominator is the two tiled periods; the average is the scope total over
	# those periods, exactly as the per-row write left it.
	is($returner->{'average'}->{'day'}->{'occurences'}, '2.50', 'the average is the scope total over two periods');
	is($returner->{'average'}->{'year'}->{'occurences'}, '2.50', 'every occupied scope carries the same average');
	is($returner->{'total'}->{'day'}->{'occurences'}, 5, 'the scope total is all five occurrences');
};

subtest 'a scope fed only by a stacked next window still reports an average' => sub {
	@scopes = ('this', '2next');
	@rows = ( row($now + 1500000000, 'f1') );
	my $s = settings();
	$s->{'s_display'} = 'occurences';
	delete $s->{'budget'};
	my $c = FakeController->new({ app => 'programming', timestamp => $now });
	my $returner = eval { Manager::inventory_details($c, $s) };
	is($@, '', 'the panel renders');

	is($returner->{'2next'}->{'day'}->{'occurences'}, 1, 'the future row lands in the stacked window');
	is($returner->{'average'}->{'day'}->{'occurences'}, '0.00', 'a scope whose total excludes the stacked window still reports a zero average, as before');
};

done_testing();
