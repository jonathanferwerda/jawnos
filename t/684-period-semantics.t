# tests-for: lib/JawnOS/Domain/Budget.pm lib/JawnOS/Controller/manager_budget2.pm lib/JawnOS/Manager/Part29.pm perl/help.pl lib/JawnOS/Controller/manager_help.pm perl/gb/03_engines_and_tools.pl
# covers:    The explicit year periods. "this year" and "in 2026" are the current
#           calendar year to now, "last year" is the previous calendar year, and
#           "in the last year" / "over the past year" / "last 12 months" are the
#           365 days before now. The legacy bare "year" stays a rolling year. The
#           spend route refuses an unknown period by name, the deterministic
#           planner picks the right period and vendor, the money action carries
#           it through unchanged, the data planner parses the same phrases, and
#           the Guide's money tool names all three explicit periods. A bare
#           period follow-up ("just this week's", "and last month") is recognised
#           as a refinement of the previous plan, and a question with content of
#           its own is not.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Time::Local qw(timegm);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Controller/manager_budget2.pm';
require 'JawnOS/Domain/VoiceFunnel.pm';

# A UTC instant, so the fixtures and the stubbed calendar share one coordinate
# space whatever zone the test box runs in.
sub utc_ts {
	my ($y, $m, $d, $h, $mi, $s) = @_;
	return timegm($s || 0, $mi || 0, $h || 0, $d, $m - 1, $y) * 1000;
}

my $NOW = utc_ts(2026, 6, 15, 12, 0, 0);

# The calendar boundaries the Budget window reads, in UTC. Only the year unit is
# used by the new shapes; the legacy day/week/month/year keep father_time's own
# arithmetic.
sub fake_bounds {
	my ($unit, $now, $week_start) = @_;
	$now = $NOW unless defined $now;
	my @t = gmtime(int($now / 1000));
	my $day = 86_400_000;
	my $base = timegm(0, 0, 0, $t[3], $t[4], $t[5]) * 1000;
	return ($base, $base + $day, 0) if $unit eq 'day';
	if ($unit eq 'week') {
		my $back = ($t[6] - ($week_start || 0) + 7) % 7;
		return ($base - $back * $day, $base - $back * $day + 7 * $day, 0);
	}
	return (timegm(0, 0, 0, 1, $t[4], $t[5]) * 1000,
		timegm(0, 0, 0, 1, $t[4] + 1, $t[5]) * 1000, 0) if $unit eq 'month';
	return (timegm(0, 0, 0, 1, 0, $t[5]) * 1000,
		timegm(0, 0, 0, 1, 0, $t[5] + 1) * 1000, 0) if $unit eq 'year';
	return ($base, $base + $day, 0);
}

# --------------------------------------------------------------- the ledger
my $dec = utc_ts(2025, 12, 15, 12, 0, 0);
my $jan = utc_ts(2026, 1, 15, 12, 0, 0);
my @ledger = (
	{ total => 99.00, vendor => 'cigarettes', timestamp => $dec },
	{ total => 10.00, vendor => 'circle_k',   timestamp => $dec },
	{ total => 42.50, vendor => 'cigarettes', timestamp => $jan },
	{ total => 5.00,  vendor => 'circle_k',   timestamp => $jan },
);

package FakeRows;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { $_[0]->{'rows'} }
package main;

sub vendor_key {
	my ($vendor) = @_;
	my $key = lc($vendor // '');
	$key =~ s/[^[:alnum:]]//g;
	return $key;
}

sub stub_ledger {
	my ($sql, @binds) = @_;
	my ($start, $end) = @binds[0, 1];
	my $vendor_key = @binds > 2 ? $binds[2] : undef;
	my ($total, $count) = (0, 0);
	foreach my $row (@ledger) {
		next if $row->{'timestamp'} < $start || $row->{'timestamp'} > $end;
		next if defined $vendor_key && vendor_key($row->{'vendor'}) ne $vendor_key;
		$total += $row->{'total'};
		$count++;
	}
	return FakeRows->new([ { total => $total, count => $count } ]);
}

# ------------------------------------------------------------- the route
package FakeBudgetController;
sub new {
	my ($class, $params) = @_;
	return bless { params => $params || {}, out => undef }, $class;
}
sub param { my ($s, $k) = @_; return $s->{'params'}{$k} }
sub render { my ($s, %how) = @_; $s->{'out'} = $how{'json'}; return; }
package main;

sub run_spend {
	my (%params) = @_;
	my $out;
	{
		no warnings 'redefine';
		local *subs::db_query = sub {
			my ($sql, @binds) = @_;
			return &stub_ledger($sql, @binds);
		};
		local *subs::period_bounds = sub { return fake_bounds(@_) };
		my $now = exists $params{'timestamp'} ? $params{'timestamp'} : $NOW;
		my $c = FakeBudgetController->new({ %params, timestamp => $now });
		Manager::action_22561($c);
		$out = $c->{'out'} || {};
	}
	return $out;
}

# A window read with no period word or no instant must still end now: an undef
# period or timestamp made father_time hand back an undef end, and the budget
# route then computed a window before the epoch, so every account read 0.00.
{
	no warnings 'redefine';
	local *subs::rightNow = sub { return $NOW };
	my ($bt, $tt) = subs::father_time({ scope => 'hour', ts => undef, lock => undef, timestamp => $NOW });
	is($bt, $NOW - 3600000, 'a window with no period word starts an hour back');
	is($tt, $NOW, 'and ends at the requested instant instead of undef');
	($bt, $tt) = subs::father_time({ scope => 'hour', ts => 'this', lock => undef, timestamp => undef });
	is($bt, $NOW - 3600000, 'a window with no timestamp starts an hour back');
	is($tt, $NOW, 'and ends now');
}

# ------------------------------------------------------- the period windows
# The 2025 December spend is outside this calendar year but inside the trailing
# year; the 2026 January spend is inside this year but outside last year.
{
	my $this = run_spend(period => 'this_year', vendor => 'cigarettes');
	is($this->{'ok'}, 1, 'this_year answers');
	is($this->{'period'}, 'this_year', 'and names the explicit period');
	is($this->{'total'}, 42.50, 'this_year counts January 2026 and excludes December 2025');
	is($this->{'count'}, 1, 'this_year counts one row');
	is($this->{'start'}, utc_ts(2026, 1, 1, 0, 0, 0), 'this_year starts on 1 January');
	is($this->{'end'}, $NOW, 'this_year ends now');
}
{
	my $cal = run_spend(period => 'calendar_year', vendor => 'cigarettes');
	is($cal->{'period'}, 'this_year', 'calendar_year is the same explicit year');
	is($cal->{'total'}, 42.50, 'calendar_year reads the same rows as this_year');
}
{
	my $trailing = run_spend(period => 'trailing_year', vendor => 'cigarettes');
	is($trailing->{'period'}, 'trailing_year', 'trailing_year names the rolling window');
	is($trailing->{'total'}, 141.50, 'trailing_year includes the December 2025 spend');
	is($trailing->{'count'}, 2, 'trailing_year counts both rows');
	is($trailing->{'start'}, $NOW - 365 * 86_400_000, 'trailing_year starts 365 days back');
	is($trailing->{'end'}, $NOW, 'trailing_year ends now');
}
{
	my $past = run_spend(period => 'past_year', vendor => 'cigarettes');
	is($past->{'period'}, 'trailing_year', 'past_year is an alias of trailing_year');
	is($past->{'total'}, 141.50, 'and reads the same rows');
}
{
	my $last = run_spend(period => 'last_year', vendor => 'cigarettes');
	is($last->{'period'}, 'last_year', 'last_year names the previous calendar year');
	is($last->{'total'}, 99.00, 'last_year counts only the December 2025 spend');
	is($last->{'count'}, 1, 'last_year counts one row');
	is($last->{'start'}, utc_ts(2025, 1, 1, 0, 0, 0), 'last_year starts on 1 January 2025');
	is($last->{'end'}, utc_ts(2026, 1, 1, 0, 0, 0), 'last_year ends on 1 January 2026');
}
{
	my $year = run_spend(period => 'year', vendor => 'cigarettes');
	is($year->{'period'}, 'year', 'the bare year keeps its legacy name');
	is($year->{'total'}, 141.50, 'the bare year stays a rolling year, so it includes December 2025');
}
{
	my $all_this = run_spend(period => 'this_year');
	is($all_this->{'total'}, 47.50, 'this_year with no vendor totals every January spend');
	my $all_last = run_spend(period => 'last_year');
	is($all_last->{'total'}, 109.00, 'last_year with no vendor totals every 2025 spend');
}

# An unknown period is still refused by name, and the message names the new ones.
{
	my $bad = run_spend(period => 'fortnight', vendor => 'cigarettes');
	is($bad->{'ok'}, 0, 'an unknown period is refused');
	like($bad->{'error'} // '', qr/this_year/, 'the refusal lists this_year');
	like($bad->{'error'} // '', qr/last_year/, 'and last_year');
	like($bad->{'error'} // '', qr/trailing_year/, 'and trailing_year');
	like($bad->{'error'} // '', qr/fortnight/, 'and quotes the value given');
	ok(!exists $bad->{'total'}, 'and returns no total');
}

# --------------------------------------------------------- the data planner
{
	my $one = help::_data_plan_period(
		help::_data_plan_normal('how many cigarettes have i had in the last year'),
		'how many cigarettes have i had in the last year');
	is($one->{'name'}, 'trailing_year', '"in the last year" is the trailing year');
	my $two = help::_data_plan_period(
		help::_data_plan_normal('how many cigarettes have i had over the past year'),
		'how many cigarettes have i had over the past year');
	is($two->{'name'}, 'trailing_year', '"over the past year" is the trailing year');
	my $three = help::_data_plan_period(
		help::_data_plan_normal('how many cigarettes have i had last year'),
		'how many cigarettes have i had last year');
	is($three->{'name'}, 'last_year', 'a bare "last year" is the previous calendar year');
	my $four = help::_data_plan_period(
		help::_data_plan_normal('how many cigarettes have i had this year'),
		'how many cigarettes have i had this year');
	is($four->{'name'}, 'this_year', '"this year" is the current calendar year');
	no warnings 'redefine';
	local *subs::rightNow = sub { $NOW };
	local *subs::period_bounds = sub { return fake_bounds(@_) };
	my ($from, $to) = help::_data_plan_period_range('trailing_year');
	is($from, $NOW - 365 * 86_400_000, 'the data trailing year starts 365 days back');
	is($to, $NOW, 'and ends now');
	# A running calendar period ends now too, so a future appointment is outside it.
	my ($this_from, $this_to) = help::_data_plan_period_range('this_year');
	is($this_from, utc_ts(2026, 1, 1, 0, 0, 0), 'the data this_year starts on 1 January');
	is($this_to, $NOW, 'and ends now, not at the next January');
	my (undef, $week_to) = help::_data_plan_period_range('this_week');
	is($week_to, $NOW, 'this_week ends now too');
}

# ------------------------------------------------- a bare period follow-up
# "Just this week's" after a data turn names only a period: the previous plan is
# the subject. The recognizer must accept the filler and refuse anything that
# adds a subject of its own.
{
	no warnings 'redefine';
	local *subs::rightNow = sub { $NOW };
	local *subs::period_bounds = sub { return fake_bounds(@_) };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_text = sub {
		my ($ms) = @_;
		my @t = gmtime(int($ms / 1000));
		return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
	};
	my $week = help::data_plan_period_refinement("just this week's");
	ok(ref $week eq 'HASH', 'a possessive bare period is a refinement');
	is($week->{'name'}, 'this_week', 'and it names this week');
	ok(defined $week->{'from'} && defined $week->{'to'}, 'with both bounds');
	cmp_ok($week->{'to'}, '>', $week->{'from'}, 'the bounds are in order');

	my $last = help::data_plan_period_refinement('and last month');
	ok(ref $last eq 'HASH', 'a connective before the period is a refinement');
	is($last->{'name'}, 'last_month', 'and it names last month');
	like($last->{'from'}, qr/^\d{4}-\d{2}-\d{2}$/,
		'a closed period keeps the planner\'s ISO dates');

	my $today = help::data_plan_period_refinement('what about today?');
	is($today && $today->{'name'}, 'today', '"what about" plus a period is a refinement');

	for my $question (
		'how many appointments last week',
		"just this week's appointments",
		'this week by app',
		'how much time was that?',
		'summarize this week',
	) {
		ok(!defined help::data_plan_period_refinement($question),
			"a question with content is not a refinement: $question");
	}
}

# ------------------------------------------------------------- the planner
sub spend_plan {
	my ($question) = @_;
	no warnings 'redefine';
	local *subs::rightNow = sub { $NOW };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_text = sub {
		my ($ms, $zone, $format) = @_;
		my @t = gmtime(int($ms / 1000));
		return sprintf('%04d', $t[5] + 1900) if defined $format && $format eq '%Y';
		return '';
	};
	return help::money_spend_plan($question);
}
{
	my $p = spend_plan('how much did I spend on cigarettes in 2026?');
	is($p->{'action'}, 'money', 'a spend question plans the money read');
	is($p->{'params'}{'mode'}, 'spend', 'in spend mode');
	is($p->{'params'}{'period'}, 'this_year', 'a named current year is this_year');
	is($p->{'params'}{'vendor'}, 'cigarettes', 'and the vendor is resolved from the words');
}
{
	my $p = spend_plan('how much did I spend on cigarettes this year?');
	is($p->{'params'}{'period'}, 'this_year', '"this year" is this_year');
	is($p->{'params'}{'vendor'}, 'cigarettes', 'with its vendor');
}
{
	my $p = spend_plan('how much did I spend on cigarettes in the last year?');
	is($p->{'params'}{'period'}, 'trailing_year', '"in the last year" is trailing_year');
	is($p->{'params'}{'vendor'}, 'cigarettes', 'with its vendor');
}
{
	my $p = spend_plan('how much did I spend on cigarettes over the past year?');
	is($p->{'params'}{'period'}, 'trailing_year', '"over the past year" is trailing_year');
}
{
	my $p = spend_plan('how much did I spend on cigarettes in the last 12 months?');
	is($p->{'params'}{'period'}, 'trailing_year', '"last 12 months" is trailing_year');
}
{
	my $p = spend_plan('how much did I spend on cigarettes last year?');
	is($p->{'params'}{'period'}, 'last_year', 'a bare "last year" is last_year, not trailing');
	is($p->{'params'}{'vendor'}, 'cigarettes', 'with its vendor');
}
{
	my $p = spend_plan('how much did I spend on cigarettes in 2025?');
	is($p->{'params'}{'period'}, 'last_year', 'the previous calendar year named is last_year');
}
{
	my $p = spend_plan('how much did I spend this year?');
	is($p->{'params'}{'period'}, 'this_year', 'a vendor-less spend question plans the period');
	ok(!exists $p->{'params'}{'vendor'}, 'and carries no vendor, so it totals all spending');
}
{
	is(spend_plan('how much did I spend on cigarettes?'), undef,
		'a spend question with no period stays with the model');
	is(spend_plan('how much did I spend on cigarettes in 2024?'), undef,
		'a year that is neither this nor last stays with the model');
	is(spend_plan('how much did I spend on groceries at walmart this year?'), undef,
		'an ambiguous vendor stays with the model');
	is(spend_plan('how much water did I drink this year?'), undef,
		'an unrelated "how much" is not caught');
	is(spend_plan('how many cigarettes did I smoke this year?'), undef,
		'a count with no spend word is not caught');
	is(spend_plan('how much time have I spent with Jam Eastman this year?'), undef,
		'a time-with-person question is not a spend total');
	is(spend_plan('how many hours have I spent with Jim Eastman this year?'), undef,
		'a how-many-hours question is not a spend total');
	is(spend_plan('how much time did I spend at the gym this year?'), undef,
		'a time-spent question is not a spend total');
	is(spend_plan('how much did I spend at the hardware store this year?')->{'params'}{'vendor'},
		'hardware store', 'a real spend-at-vendor question still plans');
}

# ---------------------------------------------------- the money action/route
package FakeMoneyController;
sub new { bless {}, shift }
package main;
{
	my @calls;
	no warnings 'redefine';
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { action => $action, opts => $opts };
		return { ok => 1, speech => 'You spent 42.50 at cigarettes this year.' };
	};
	my $out = Manager::guide_verb_execute(FakeMoneyController->new,
		{ action => 'money', mode => 'spend', period => 'this_year', vendor => 'cigarettes' },
		{ scope_app => 'configure' });
	is($out, 'You spent 42.50 at cigarettes this year.', 'the money tool speaks the spend answer');
	is($calls[-1]{action}{'do'}, 'spend_summary', 'spend maps to the spend summary');
	is($calls[-1]{action}{'params'}{'period'}, 'this_year', 'the explicit period passes through unchanged');
	is($calls[-1]{action}{'params'}{'vendor'}, 'cigarettes', 'and the vendor passes through');
}

# --------------------------------------------------------- the prompt text
{
	my ($tool) = grep { ($_->{'name'} // '') eq 'money' } @gb::guide_tools;
	ok($tool, 'the money tool is declared');
	like($tool->{'desc'}, qr/this_year/, 'the prompt names this_year');
	like($tool->{'desc'}, qr/last_year/, 'and last_year');
	like($tool->{'desc'}, qr/trailing_year/, 'and trailing_year');
	like($tool->{'desc'}, qr/in the last year/i, 'and explains "in the last year"');
	like($tool->{'desc'}, qr/last 12 months/i, 'and "last 12 months"');
	like($tool->{'desc'}, qr/previous calendar year/i, 'and names last_year as the previous calendar year');
	like($tool->{'desc'}, qr/legacy rolling year/i, 'and says the bare year stays rolling');
}

# ------------------------------------------------------- the spoken label
# The route returns the canonical period; the speech must name it rather than
# falling back to the month label it used for every window.
{
	my ($spend) = grep {
		($_->{'app'} // '') eq 'budget' && ($_->{'do'} // '') eq 'spend_summary'
	} @gb::app_actions;
	ok($spend, 'the spend_summary app action is registered');
	ok(ref $spend->{'speech'} eq 'CODE', 'and carries a real speech');
	my $say = sub {
		return $spend->{'speech'}->({ period => $_[0], total => 7638.71 }, {});
	};
	is($say->('this_year'), 'You spent 7638.71 this year.',
		'this_year is spoken as this year');
	is($say->('last_year'), 'You spent 7638.71 last year.',
		'last_year is spoken as last year');
	is($say->('trailing_year'), 'You spent 7638.71 the last 12 months.',
		'trailing_year is spoken as the last 12 months');
	is($say->('year'), 'You spent 7638.71 the last year.',
		'the legacy year is spoken as the last year');
	is($say->('month'), 'You spent 7638.71 this month.',
		'month is still spoken as this month');
	is($say->('day'), 'You spent 7638.71 today.', 'day is still today');
	is($say->('week'), 'You spent 7638.71 this week.', 'week is still this week');
	my $at = $spend->{'speech'}->({ period => 'trailing_year', total => 7968.50, vendor => 'cigarettes' }, {});
	is($at, 'You spent 7968.50 at cigarettes the last 12 months.',
		'the vendor and the trailing window both read');
}

# --------------------------------------------------------- the agenda follow-up
# "What's after that?" carries the row just spoken as `after`; the next read
# starts strictly past it instead of answering with the same appointment again.
{
	my @appts = (
		{ uuid => 'a', app => 'work', type => 'start', timestamp => $NOW + 3_600_000, duration => 1_800_000, notes => '' },
		{ uuid => 'b', app => 'work', type => 'start', timestamp => $NOW + 7_200_000, duration => 1_800_000, notes => '' },
		{ uuid => 'c', app => 'work', type => 'start', timestamp => $NOW + 10_800_000, duration => 1_800_000, notes => '' },
	);
	no warnings 'redefine';
	local *subs::rightNow = sub { $NOW };
	local *subs::setting_grabber = sub { return undef };
	local *Manager::help_app_visible = sub { return 1 };
	local *subs::db_query = sub {
		my ($sql, @binds) = @_;
		# Name lookups and settings reads still pass through this seam; only the
		# agenda's own appointments query is answered from the fixture.
		return FakeRows->new([]) unless $sql =~ /\bfrom appointments\b/;
		my $bound = (defined $binds[0] && $binds[0] =~ /^\d+$/) ? $binds[0] + 0 : 0;
		my $strict = $sql =~ /cast\(timestamp as integer\) > \?/ ? 1 : 0;
		my @out = grep {
			$strict ? $_->{'timestamp'} > $bound : $_->{'timestamp'} >= $bound
		} @appts;
		return FakeRows->new(\@out);
	};
	my $first = &subs::voice_funnel_agenda_answer("what's my next appointment", {});
	ok($first && $first->{'handled'}, 'the next appointment is answered');
	is($first->{'timestamp'}, $NOW + 3_600_000, 'and it is the first row');

	my $after = &subs::voice_funnel_agenda_answer("what's after that?", { after => $first->{'timestamp'} });
	ok($after && $after->{'handled'}, 'a follow-up is answered from the anchor');
	is($after->{'timestamp'}, $NOW + 7_200_000, 'with the row after it, not the same one');
	like($after->{'speech'}, qr/2pm/, 'and its own clock is spoken');
	unlike($after->{'speech'}, qr/1pm/, 'not the anchor\'s clock again');

	my $skip = &subs::voice_funnel_agenda_answer("what's after that?", { after => $first->{'timestamp'}, skip => 1 });
	is($skip->{'timestamp'}, $NOW + 10_800_000, 'skip steps one further past the anchor');
}

done_testing();
