# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Recall.pm lib/JawnOS/Controller/manager_store.pm lib/JawnOS/Controller/manager_misc.pm perl/gb/09_voice_actions_house.pl
# covers:    The voice-audit read rows: the agenda's next appointment speaks its
#           duration (and its end or the time before it), a person's age comes
#           from the saved birthday in the person path, the recall count names
#           how many people the house knows, tasks answer expired and the next
#           future renewal, a weight average is a mean over the period, and the
#           weather resolver answers sunrise and sunset. The warehouse journal
#           reads a day's arrivals and the store's sales read today or a period.
#           Every resolver leaves the turn when the house has no reading.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojolicious;
use Mojo::Transaction::HTTP;
use Mojo::JSON qw(encode_json decode_json);

require 'JawnOS/Domain/VoiceFunnel.pm';
require 'JawnOS/Domain/Recall.pm';
require 'JawnOS/Domain/Clock.pm';
require 'JawnOS/Controller/manager_store.pm';
require 'JawnOS/Controller/manager_misc.pm';
require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';

{ package FakeQuery;
  sub hashes { return $_[0]->{'rows'} || [] }
  sub hash   { return $_[0]->{'row'} }
}

# A fixed clock: Tuesday, December 2 2025 at 15:00 UTC. The suite pins TZ=UTC.
my $NOW = ts(2025, 12, 2, 15, 0, 0);
my $DAY = 86400000;

# ------------------------------------------------------------ recall count
{
	local *subs::rightNow = sub { $NOW };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_adopt = sub { sub { } };
	local *subs::_recall_person_apps = sub { [ 'casey', 'alice', 'hidden_person' ] };
	local *subs::_recall_app_visible = sub { ($_[0] // '') ne 'hidden_person' };
	my $r = &subs::voice_recall_answer('How many people do I know?', { chip_id => 'dev' });
	ok($r, 'the recall count answers how many people I know');
	is($r->{'count'}, 2, 'it counts the visible person apps only');
	like($r->{'speech'}, qr/You know 2 people\./, 'and speaks the count');

	$r = &subs::voice_recall_answer('How many people have I seen?', { chip_id => 'dev' });
	ok(!defined $r, 'a seen-count question is not claimed as a people count');

	$r = &subs::voice_recall_answer('How many contacts do I have?', { chip_id => 'dev' });
	is($r->{'count'}, 2, 'the contacts shape reads the same list');

	local *subs::_recall_person_apps = sub { [] };
	$r = &subs::voice_recall_answer('How many people do I know?', { chip_id => 'dev' });
	ok(!defined $r, 'a house with no people leaves the turn');
}

# ------------------------------------------------------------ person age
{
	my $BIRTH = ts(1980, 2, 12, 0, 0, 0);
	my $BIRTH_TEXT = 'February 12, 1980';
	local *subs::rightNow = sub { $NOW };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_adopt = sub { sub { } };
	local *subs::guide_resolve_target = sub { { ok => 1, target => { app => 'casey', name => 'Casey' } } };
	local *Manager::help_app_visible = sub { 1 };
	local *subs::saved_birthday_ms = sub { $BIRTH };
	local *subs::saved_birthdays = sub { {} };
	local *subs::setting_grabber = sub { $BIRTH_TEXT };
	local *subs::format_name = sub { 'Casey' };
	local *subs::unformat_name = sub { 'casey' };

	my $r = &subs::voice_funnel_person_answer('How old is Casey?', {});
	ok($r, 'the person resolver answers an age');
	is($r->{'speech'}, 'Casey is 45 years old.', 'the age is whole years from the saved birthday');

	$r = &subs::voice_funnel_person_answer('What age is Casey?', {});
	is($r->{'speech'}, 'Casey is 45 years old.', 'the what-age shape reads the same age');

	$r = &subs::voice_funnel_person_answer('When was Casey born?', {});
	like($r->{'speech'}, qr/February 12, 1980/, 'the born shape names the date');
	like($r->{'speech'}, qr/45 years old/, 'and the age it gives');

	# A birthday saved as a month and day has no year to count from.
	$BIRTH_TEXT = 'February 12';
	$r = &subs::voice_funnel_person_answer('How old is Casey?', {});
	ok($r, 'a birthday without a year still answers');
	like($r->{'speech'}, qr/year is not recorded/, 'but says the year is missing');
	unlike($r->{'speech'}, qr/\d+ years old/, 'and never invents an age');

	local *subs::saved_birthday_ms = sub { undef };
	$r = &subs::voice_funnel_person_answer('How old is Casey?', {});
	ok(!defined $r, 'a person with no saved birthday leaves the turn');
}

# ------------------------------------------------------------ tasks: expired
{
	local *subs::rightNow = sub { $NOW };
	local *subs::period_bounds = sub { ($NOW, $NOW + $DAY) };
	local *subs::task_renewal_anchor = sub { $_[0] + 0 };
	local *subs::format_name = sub { my $s = $_[0] // ''; $s =~ s/_/ /g; return ucfirst $s };
	local *Manager::help_app_visible = sub { 1 };
	local *subs::_voice_funnel_task_apps = sub { ('chores') };

	my @TASKS = (
		{ uuid => 't1', task => 'water plants', completed => 'off', expired => 1 },
		{ uuid => 't2', task => 'sweep',        completed => 'on' },
	);
	local *subs::_voice_funnel_task_list = sub { [ map { { %$_ } } @TASKS ] };
	my $r = &subs::voice_funnel_task_answer('What tasks have expired?', { chip_id => 'dev' });
	ok($r, 'the task resolver answers expired tasks');
	like($r->{'speech'}, qr/one expired task/, 'it counts the expired row');
	like($r->{'speech'}, qr/water plants/i, 'and names it');

	$r = &subs::voice_funnel_task_answer('Which tasks did I let slide?', { chip_id => 'dev' });
	ok($r, 'the let-slide shape reads expired tasks too');

	local *subs::_voice_funnel_task_list = sub { [ { uuid => 't2', task => 'sweep', completed => 'on' } ] };
	$r = &subs::voice_funnel_task_answer('Show my expired tasks.', { chip_id => 'dev' });
	ok($r, 'a list with none expired is still a reading');
	like($r->{'speech'}, qr/no expired tasks/, 'and says there are none');

	local *subs::_voice_funnel_task_apps = sub { () };
	$r = &subs::voice_funnel_task_answer('What tasks have expired?', { chip_id => 'dev' });
	ok(!defined $r, 'no task list at all leaves the turn');
}

# ------------------------------------------------------------ tasks: next due
{
	local *subs::rightNow = sub { $NOW };
	local *subs::period_bounds = sub { ($NOW, $NOW + $DAY) };
	local *subs::task_renewal_anchor = sub { $_[0] + 0 };
	local *subs::format_name = sub { my $s = $_[0] // ''; $s =~ s/_/ /g; return ucfirst $s };
	local *Manager::help_app_visible = sub { 1 };
	local *subs::_voice_funnel_task_apps = sub { ('chores') };

	# A task ticked three days ago on a weekly cycle is not open yet, but its
	# next renewal is four days ahead: that is the next task due.
	my @TASKS = (
		{ uuid => 'a', task => 'clean gutters', completed => 'on', renew_freq => 7 * $DAY, last_completed => $NOW - 3 * $DAY },
		{ uuid => 'b', task => 'change filter', completed => 'on', renew_freq => 14 * $DAY, last_completed => $NOW - 2 * $DAY },
	);
	local *subs::_voice_funnel_task_list = sub { [ map { { %$_ } } @TASKS ] };
	my $r = &subs::voice_funnel_task_answer("What's my next task due?", { chip_id => 'dev' });
	ok($r, 'the task resolver answers the next renewal');
	like($r->{'speech'}, qr/clean gutters/i, 'it picks the earliest future renewal');
	like($r->{'speech'}, qr/due/, 'and speaks the day it is due');

	# An overdue renewal steps forward by whole intervals instead of vanishing.
	local *subs::_voice_funnel_task_list = sub {
		[ { uuid => 'c', task => 'water plants', completed => 'on', renew_freq => 7 * $DAY, last_completed => $NOW - 10 * $DAY } ]
	};
	$r = &subs::voice_funnel_task_answer("What's my next task due?", { chip_id => 'dev' });
	ok($r, 'an overdue task still has a next renewal');
	like($r->{'speech'}, qr/water plants/i, 'and is named');

	local *subs::_voice_funnel_task_list = sub {
		[ { uuid => 'd', task => 'stretch', completed => 'off', renew_freq => 0, last_completed => $NOW - $DAY } ]
	};
	$r = &subs::voice_funnel_task_answer("What's my next task due?", { chip_id => 'dev' });
	ok(!defined $r, 'a task with no renewal leaves the turn');
}

# ------------------------------------------------------------ weight average
{
	local *subs::rightNow = sub { $NOW };
	local *subs::voice_funnel_self_app = sub { 'jon_ferwerda' };
	local *subs::period_bounds = sub {
		my ($unit, $at) = @_;
		$at = $NOW unless defined $at;
		return ($at - 30 * $DAY, $at + $DAY) if $unit eq 'month';
		return ($at - 7 * $DAY, $at + $DAY) if $unit eq 'week';
		return ($at - 365 * $DAY, $at + $DAY) if $unit eq 'year';
		return ($at - $DAY, $at + $DAY);
	};
	local *subs::_voice_funnel_measure_readings = sub {
		return [ { value => 170, ts => $NOW - 2 * $DAY }, { value => 180, ts => $NOW - $DAY } ];
	};
	local *subs::_voice_funnel_measure_unit = sub { 'lb' };

	my $r = &subs::voice_funnel_measure_answer("What's my average weight this month?", {});
	ok($r, 'the measure resolver answers an average');
	is($r->{'count'}, 2, 'it counts every reading in the period');
	like($r->{'speech'}, qr/average weight this month/, 'and names the period');
	like($r->{'speech'}, qr/175 lb/, 'the mean is the mean of the readings, not the latest');

	$r = &subs::voice_funnel_measure_answer("What's my average weight last month?", {});
	like($r->{'speech'}, qr/average weight last month/, 'last month is its own period');

	local *subs::_voice_funnel_measure_readings = sub { [] };
	$r = &subs::voice_funnel_measure_answer("What's my average weight this month?", {});
	ok(!defined $r, 'a period with no readings leaves the turn');
}

# ------------------------------------------------------------ agenda duration
{
	my $START = $NOW + 2 * 3600000;
	local *subs::rightNow = sub { $NOW };
	local *subs::setting_grabber = sub { '' };
	local *Manager::help_app_visible = sub { 1 };
	local *subs::private_reachable_now = sub { 0 };
	local *subs::private_revealed = sub { 0 };
	local *subs::appointment_private_now = sub { 0 };
	local *subs::format_name = sub { my $s = $_[0] // ''; $s =~ s/_/ /g; return ucfirst $s };
	local *subs::duration_sayer = sub { '2h' };
	my @ROWS = ( {
		uuid => 'e1', app => 'dentist', type => 'start', timestamp => "$START",
		duration => '1800000', notes => 'Dentist',
	} );
	local *subs::db_query = sub { bless { rows => [ map { { %$_ } } @ROWS ] }, 'FakeQuery' };

	my $r = &subs::voice_funnel_agenda_answer('How long is my next appointment?', { chip_id => 'dev' });
	ok($r && $r->{'which'} eq 'next', 'the agenda answers the next appointment');
	is($r->{'duration'}, 1800000, 'it carries the recorded duration');
	like($r->{'speech'}, qr/for 30 minutes/, 'and speaks how long it lasts');

	$r = &subs::voice_funnel_agenda_answer('When does my next appointment end?', { chip_id => 'dev' });
	like($r->{'speech'}, qr/ends at 5:30pm/, 'the end shape adds the duration to the start');

	$r = &subs::voice_funnel_agenda_answer('How much time before my next appointment?', { chip_id => 'dev' });
	like($r->{'speech'}, qr/in 2h/, 'the time-before shape speaks the gap');

	@ROWS = ();
	$r = &subs::voice_funnel_agenda_answer('How long is my next appointment?', { chip_id => 'dev' });
	ok(!defined $r, 'no future appointment leaves the turn');
}

# ------------------------------------------------------------ sunrise / sunset
{
	local *subs::rightNow = sub { $NOW };
	local *subs::weather_day_key = sub { '2025-12-02' };
	local *subs::weather_fetch = sub {
		return { daily => [
			{ date => '2025-12-02', sunrise => '2025-12-02T07:41', sunset => '2025-12-02T16:52' },
			{ date => '2025-12-03', sunrise => '2025-12-03T07:42', sunset => '2025-12-03T16:53' },
		] };
	};
	local *subs::_voice_funnel_weather_location = sub { (42.5, -82.1, 'here') };
	local *subs::_voice_funnel_weather_target = sub { undef };

	my $r = &subs::voice_funnel_weather_answer('', 'sun', "When's sunset?");
	ok($r && $r->{'what'} eq 'sun', 'the weather resolver answers the sun');
	is($r->{'speech'}, 'The sun sets today at 4:52 PM.', 'sunset is spoken in the local clock');

	local *subs::_voice_funnel_weather_target = sub {
		return { from => '2025-12-03', to => '2025-12-03', label => 'tomorrow' };
	};
	$r = &subs::voice_funnel_weather_answer('', 'sun', "When's sunrise tomorrow?");
	is($r->{'speech'}, 'The sun rises tomorrow at 7:42 AM.', 'tomorrow reads the next forecast day');

	local *subs::weather_fetch = sub {
		return { daily => [ { date => '2025-12-02', sunrise => '', sunset => '' } ] };
	};
	local *subs::_voice_funnel_weather_target = sub { undef };
	$r = &subs::voice_funnel_weather_answer('', 'sun', "When's sunset?");
	ok(!defined $r, 'a forecast with no sun time leaves the turn');

	# The fast path recognises the sun's own words without a weather noun.
	{
		local *subs::voice_funnel_note_answer = sub { undef };
		local *subs::voice_funnel_task_answer = sub { undef };
		local *subs::voice_funnel_measure_answer = sub { undef };
		local *subs::voice_recall_answer = sub { undef };
		local *subs::voice_travel_answer = sub { undef };
		local *subs::voice_media_answer = sub { undef };
		local *subs::voice_daily_answer = sub { undef };
		local *subs::voice_life_answer = sub { undef };
		local *subs::voice_errand_answer = sub { undef };
		local *subs::voice_machine_answer = sub { undef };
		local *subs::voice_world_answer = sub { undef };
		my @what;
		local *subs::voice_funnel_weather_answer = sub {
			my ($when, $what) = @_;
			push @what, $what;
			return { handled => 1, what => $what, speech => 'sun' };
		};
		&subs::voice_funnel_fast("When's sunset?");
		&subs::voice_funnel_fast('What time does the sun go down?');
		&subs::voice_funnel_fast("When's sunrise tomorrow?");
		is_deeply(\@what, [ 'sun', 'sun', 'sun' ], 'the fast path sends each sun shape to the sun branch');
	}
}

# ------------------------------------------------------------ store sales period
{
	my ($DAY_START, $DAY_END) = ($NOW - $DAY, $NOW + $DAY);
	my ($WEEK_START, $WEEK_END) = ($NOW - 7 * $DAY, $NOW + $DAY);
	local *subs::rightNow = sub { $NOW };
	local *Manager::handbook_day_bounds = sub { { start => $DAY_START, end => $DAY_END } };
	local *subs::period_bounds = sub {
		my ($unit) = @_;
		return ($WEEK_START, $WEEK_END) if $unit eq 'week';
		return ($DAY_START, $DAY_END);
	};
	my @ARGS;
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		push @ARGS, [ @args ];
		return bless { rows => [ {
			uuid => 's1', timestamp => "$NOW",
			data => encode_json({ numbers => { total => 12.5 }, register => { items => [ 'a', 'b' ] } }),
		} ] }, 'FakeQuery';
	};

	my $app = Mojolicious->new(quiet => 1);
	my @keep;
	my $controller = sub {
		my ($path) = @_;
		my $tx = Mojo::Transaction::HTTP->new;
		$tx->req->method('GET');
		$tx->req->url->path($path);
		push @keep, $tx;
		return $app->build_controller($tx);
	};

	my $c = $controller->('/manager/store/sales/today');
	&main::Manager::action_50206($c);
	my $today = $c->res->json;
	ok($today && $today->{'ok'}, 'the store sales route answers');
	is($today->{'period'}, 'today', 'today is the default period');
	is($today->{'count'}, 1, 'it counts the day\'s sale');
	is($today->{'total'}, 12.5, 'and totals it');
	is_deeply($ARGS[-1], [ 'sale', $DAY_START, $DAY_END ], 'today reads the handbook day bounds');

	$c = $controller->('/manager/store/sales/today');
	$c->req->url->query({ period => 'week' });
	&main::Manager::action_50206($c);
	my $week = $c->res->json;
	is($week->{'period'}, 'this week', 'the week period is named back');
	is_deeply($ARGS[-1], [ 'sale', $WEEK_START, $WEEK_END ], 'the week period reads the week bounds');

	$c = $controller->('/manager/store/sales/today');
	$c->req->url->query({ period => 'fortnight' });
	&main::Manager::action_50206($c);
	my $bad = $c->res->json;
	ok($bad && !$bad->{'ok'}, 'an unknown period is refused rather than guessed');
}

# ------------------------------------------------------------ warehouse day arrivals
{
	local *subs::rightNow = sub { $NOW };
	local *subs::unformat_name = sub { my $s = $_[0] // ''; $s =~ s/[^a-z0-9]+/_/g; return $s };
	local *subs::period_bounds = sub { ($NOW - $DAY, $NOW + $DAY) };
	local *subs::clock_zone_text = sub { 'Tue Dec 02 2025, 3:00PM' };
	local *subs::db_query = sub {
		return bless { rows => [ {
			item => 'coffee', quantity => '2', unit => 'each', place => 'pantry',
			type => 'stock_in', timestamp => "$NOW", data => '{"reason":"gift"}',
		} ] }, 'FakeQuery';
	};

	my $app = Mojolicious->new(quiet => 1);
	my @keep;
	my $controller = sub {
		my ($path) = @_;
		my $tx = Mojo::Transaction::HTTP->new;
		$tx->req->method('GET');
		$tx->req->url->path($path);
		push @keep, $tx;
		return $app->build_controller($tx);
	};

	my $c = $controller->('/manager/warehouse/journal');
	$c->req->url->query({ period => 'today' });
	&main::Manager::action_5474($c);
	my $j = $c->res->json;
	ok($j && $j->{'ok'}, 'the warehouse journal reads a day of arrivals');
	is($j->{'period'}, 'today', 'it names the day');
	is($j->{'count'}, 1, 'it counts the arrival');
	is($j->{'arrivals'}[0]{'item'}, 'coffee', 'and names the item');
	is($j->{'arrivals'}[0]{'quantity'}, 2, 'with its quantity');
	is($j->{'arrivals'}[0]{'reason'}, 'gift', 'and why it arrived');

	local *subs::db_query = sub { bless { rows => [] }, 'FakeQuery' };
	$c = $controller->('/manager/warehouse/journal');
	$c->req->url->query({ period => 'today' });
	&main::Manager::action_5474($c);
	$j = $c->res->json;
	ok($j && $j->{'ok'} && $j->{'count'} == 0, 'a day with no arrivals is an empty reading');
}

# ------------------------------------------------------------ voice actions
{
	local *subs::format_name = sub { my $s = $_[0] // ''; $s =~ s/_/ /g; return ucfirst $s };
	local *subs::numeric_formatter = sub { return $_[0] + 0 };

	my ($sales) = grep { ($_->{'app'} // '') eq 'store' && ($_->{'do'} // '') eq 'sales_today' } @gb::app_actions;
	ok($sales, 'the store sales-today action is declared');
	ok($sales && exists $sales->{'params'}{'period'}, 'and it takes an optional period');
	like($sales->{'speech'}->({ ok => 1, period => 'this week', count => 2, total => 25.5, items => 3 }),
		qr/this week/, 'its speech names the period');
	like($sales->{'speech'}->({ ok => 1, period => 'this week', count => 0 }),
		qr/not sold anything this week/, 'and says when the period sold nothing');

	my ($journal) = grep { ($_->{'app'} // '') eq 'warehouse' && ($_->{'do'} // '') eq 'journal' } @gb::app_actions;
	ok($journal, 'the warehouse journal action is declared');
	ok($journal && exists $journal->{'params'}{'period'}, 'and it takes a period');
	like($journal->{'speech'}->({ ok => 1, period => 'today', count => 1,
		arrivals => [ { item => 'coffee', quantity => 2, unit => 'each' } ] }),
		qr/coffee/i, 'its speech names an arrival');
	like($journal->{'speech'}->({ ok => 1, period => 'today', count => 0 }),
		qr/Nothing came into the warehouse today/, 'and says when nothing arrived');
}

done_testing();
