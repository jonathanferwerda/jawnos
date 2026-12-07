# tests-for: lib/JawnOS/Manager/Part19.pm lib/JawnOS/Controller/manager_budget.pm templates/budget/runway.html.ep public/js/manager/budget/02_runway.js public/js/manager/budget.js public/css/manager.css public/css/universal.css perl/help/topics_people.pl perl/gb/09_voice_actions_house.pl
# covers:    the Runway view: its calendar buckets, the projection that adds promised money to the trailing pace, the date the balance crosses the floor, and the chart a click opens a period from.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;

my $ROOT = repo_root();
require "$ROOT/lib/JawnOS/Manager/Part19.pm";

# The Runway view reads the money ledger backwards over whole periods to get a
# pace, then forward over what has been promised to get a date. The calendar and
# the walk are pure, so they are exercised here without a database; the wiring
# that shows them (the display, the partial, the chart and its click) is pinned
# by source checks at the end.

my $day = 86400000;

# --- the calendar sits on the house's own boundaries ------------------------
is(JawnOSTest::ymd(Manager::accounting_runway_bucket_start('day', ts(2026, 11, 4, 15, 30))),
	'2026-11-04', 'a day starts at local midnight');
# 2026-11-04 is a Wednesday; the budget windows count weeks from Sunday
is(JawnOSTest::ymd(Manager::accounting_runway_bucket_start('week', ts(2026, 11, 4, 15, 30))),
	'2026-11-01', 'a week starts on the Sunday before it');
is(JawnOSTest::ymd(Manager::accounting_runway_bucket_start('month', ts(2026, 11, 4))),
	'2026-11-01', 'a month starts on its first');
is(JawnOSTest::ymd(Manager::accounting_runway_bucket_start('quarter', ts(2026, 11, 4))),
	'2026-10-01', 'November belongs to the quarter that opened in October');
is(JawnOSTest::ymd(Manager::accounting_runway_bucket_start('year', ts(2026, 11, 4))),
	'2026-01-01', 'a year starts on its first');

is(JawnOSTest::ymd(Manager::accounting_runway_step(ts(2026, 11, 1), 'month', 1)),
	'2026-12-01', 'a month step crosses the calendar, not thirty days');
is(JawnOSTest::ymd(Manager::accounting_runway_step(ts(2026, 10, 1), 'quarter', 1)),
	'2027-01-01', 'a quarter step is three months');
is(JawnOSTest::ymd(Manager::accounting_runway_step(ts(2026, 11, 1), 'week', 1)),
	'2026-11-08', 'a week step is seven days');

# --- the reading the buttons show ------------------------------------------
is_deeply(Manager::accounting_runway_units(), [qw(day week month quarter year)],
	'the five readings are the five buckets');
is(Manager::accounting_runway_shape('day')->{'back'}, 14, 'a day reads two weeks back');
is(Manager::accounting_runway_shape('year')->{'ahead'}, 5, 'a year reads five years ahead');
is(Manager::accounting_runway_shape('nonsense')->{'back'}, 12,
	'an unknown reading falls back to months rather than failing');

{
	my $bounds = Manager::accounting_runway_edges('month', ts(2026, 11, 4), 2, 2);
	my @edges = @{ $bounds->{'edges'} };
	is(scalar @edges, 6, 'two back, this one, two ahead: six boundaries');
	is(JawnOSTest::ymd($edges[0]), '2026-09-01', 'the window opens two months back');
	is(JawnOSTest::ymd($edges[-1]), '2027-02-01', 'and closes two months on');
	is(Manager::accounting_runway_slot(\@edges, ts(2026, 11, 4)), 2, 'now is in the third bucket');
	is(Manager::accounting_runway_slot(\@edges, ts(2026, 9, 1)), 0, 'the first instant is in the first bucket');
	is(Manager::accounting_runway_slot(\@edges, ts(2025, 1, 1)), 0, 'a row before the window lands in the first');
	is(Manager::accounting_runway_slot(\@edges, ts(2030, 1, 1)), 4, 'a row after it lands in the last');
}

# --- the estimate window is the person's choice ---------------------------
{
	my $now = ts(2026, 11, 15);
	is(JawnOSTest::ymd(Manager::accounting_runway_lookback_start('week', $now)), '2026-11-08',
		'a week looks back seven days');
	is(JawnOSTest::ymd(Manager::accounting_runway_lookback_start('month', $now)), '2026-10-15',
		'a month looks back one calendar month');
	is(JawnOSTest::ymd(Manager::accounting_runway_lookback_start('quarter', $now)), '2026-08-15',
		'a quarter looks back three');
	is(JawnOSTest::ymd(Manager::accounting_runway_lookback_start('year', $now)), '2025-11-15',
		'a year looks back twelve');
	is(JawnOSTest::ymd(Manager::accounting_runway_lookback_start('decade', $now)), '2016-11-15',
		'a decade looks back a hundred and twenty');
	is(JawnOSTest::ymd(Manager::accounting_runway_lookback_start('all', $now, ts(2020, 1, 2))), '2020-01-02',
		'all time starts at the first row the ledger holds');
	is(JawnOSTest::ymd(Manager::accounting_runway_lookback_start('nonsense', $now)), '2026-10-15',
		'an unknown window reads as a month');
	is_deeply(Manager::accounting_runway_lookbacks(),
		[qw(week month quarter year decade all)],
		'the dropdown offers six windows');
}

# --- the walk: a pace that burns, a floor it reaches -----------------------
{
	my $now = ts(2026, 11, 15);
	my $bounds = Manager::accounting_runway_edges('month', $now, 2, 3);
	my $edges = $bounds->{'edges'};
	my $runway = Manager::accounting_runway_steps({
		unit => 'month',
		now => $now,
		edges => $edges,
		opening => 3000,
		reserve => 0,
		pace_from => $edges->[0],
		moves => [
			{ timestamp => ts(2026, 9, 10), total => -1000, movement => 'expense', app => 'store' },
			{ timestamp => ts(2026, 10, 10), total => -1000, movement => 'expense', app => 'store' },
			{ timestamp => ts(2026, 11, 2), total => 200, movement => 'income', app => 'work' },
			{ timestamp => ts(2026, 11, 3), total => -300, movement => 'expense', app => 'store' },
		],
		bills => [
			{ timestamp => ts(2026, 12, 5), total => 500, vendor => 'Landlord', app => 'home' },
		],
		owed => [ { timestamp => $now, total => 100 } ],
	});

	my @b = @{ $runway->{'buckets'} };
	is(scalar @b, 6, 'two past, this one, three ahead');
	is($b[0]->{'kind'}, 'past', 'September is behind us');
	is($b[1]->{'kind'}, 'past', 'October is behind us');
	is($b[2]->{'kind'}, 'current', 'November is now');
	is($b[3]->{'kind'}, 'future', 'December is ahead');

	is($b[0]->{'balance'}, 2000, 'September closes the opening 3000 less its 1000');
	is($b[1]->{'balance'}, 1000, 'October closes another 1000 down');
	is($b[2]->{'balance'}, 900, 'November is 200 in and 300 out');
	is($b[2]->{'actual_in'}, 200, 'the income is counted as in');
	is($b[2]->{'actual_out'}, -300, 'the expense keeps its negative sign');
	is($runway->{'balance'}, 900, 'the balance now is the walk’s own');
	is($runway->{'available'}, 900, 'with no floor set, all of it is available');

	# The pace is a rate over the chosen window, then read against each bucket.
	# 75 days from 1 Sep to 15 Nov carry a net of -2100, so -28 a day.
	my $span_days = ($now - $edges->[0]) / 86400000;
	my $rate = -2100 / $span_days;
	is(sprintf('%.4f', $runway->{'pace_per_day'}), sprintf('%.4f', $rate),
		'the pace is the net rate of the estimate window');
	is(sprintf('%.2f', $runway->{'pace'}), sprintf('%.2f', $rate * 30),
		'read per month for the headline');

	# A bill is reported, never added on top: the pace already paid the bills of
	# the periods it covers, and adding them again was the double count.
	is($b[3]->{'planned_net'}, 0, 'a scheduled bill is not dated-ahead money');
	is($b[3]->{'bills_net'}, -500, 'December still reports its 500 bill');
	is($b[2]->{'owed'}, 100, 'money already owed lands on the period you are in');
	is($b[2]->{'bills_net'}, -100, 'and is reported there too');

	my $november = 900 + $rate * (($edges->[3] - $now) / 86400000);
	is(sprintf('%.2f', $b[2]->{'projected_net'}),
		sprintf('%.2f', $rate * (($edges->[3] - $now) / 86400000)),
		'the rest of November is the pace to its end');
	is(sprintf('%.2f', $b[2]->{'projected_balance'}), sprintf('%.2f', $november),
		'so November is projected to close part way down');
	is(sprintf('%.2f', $b[3]->{'projected_balance'}),
		sprintf('%.2f', $november + $rate * (($edges->[4] - $edges->[3]) / 86400000)),
		'December carries the pace alone — the 500 bill is not counted twice');

	ok(defined $runway->{'runway_at'}, 'the projection runs out inside the window');
	ok($runway->{'runway_at'} > ts(2026, 12, 1), 'the money lasts into December');
	ok($runway->{'runway_at'} < ts(2026, 12, 31), 'but not to the end of it');
	cmp_ok($runway->{'runway_days'}, '>', 15, 'the runway is the days between now and that date');
	cmp_ok($runway->{'runway_days'}, '<', 46, 'and is less than a month and a half');

	is($runway->{'bills_total'}, -600, 'the bills ahead are summed for the headline');
	is($runway->{'has_history'}, 1, 'movement in the window is a history to read');
	is($runway->{'estimate_from'}, $edges->[0], 'the estimate window is the one asked for');
}

# --- a short window does not drag in old spending -------------------------
{
	my $now = ts(2026, 11, 15);
	my $bounds = Manager::accounting_runway_edges('month', $now, 2, 2);
	my $recent = Manager::accounting_runway_steps({
		unit => 'month', now => $now, edges => $bounds->{'edges'},
		opening => 6000, reserve => 0,
		pace_from => Manager::accounting_runway_lookback_start('month', $now),
		moves => [
			{ timestamp => ts(2026, 9, 5), total => -5000, movement => 'expense', app => 'one_off' },
			{ timestamp => ts(2026, 10, 20), total => -100, movement => 'expense', app => 'store' },
		],
	});
	my $all = Manager::accounting_runway_steps({
		unit => 'month', now => $now, edges => $bounds->{'edges'},
		opening => 6000, reserve => 0,
		pace_from => ts(2026, 1, 1),
		moves => [
			{ timestamp => ts(2026, 9, 5), total => -5000, movement => 'expense', app => 'one_off' },
			{ timestamp => ts(2026, 10, 20), total => -100, movement => 'expense', app => 'store' },
		],
	});
	is($recent->{'balance'}, 900, 'the old 5000 still moved the balance');
	cmp_ok($recent->{'pace_per_day'}, '>', -5, 'but a month estimate does not read it as a monthly cost');
	cmp_ok($all->{'pace_per_day'}, '<', $recent->{'pace_per_day'},
		'while the all-time window does carry it');
	ok(!defined $recent->{'runway_at'}, 'so the short window sees no burnout in sight');
	ok(defined $all->{'runway_at'}, 'while the long one still finds a date');
}

# --- a house with no history is not given a guess --------------------------
{
	my $now = ts(2026, 11, 15);
	my $bounds = Manager::accounting_runway_edges('month', $now, 2, 2);
	my $runway = Manager::accounting_runway_steps({
		unit => 'month', now => $now, edges => $bounds->{'edges'},
		opening => 500, reserve => 0, moves => [], bills => [], owed => [],
	});
	is($runway->{'has_history'}, 0, 'a window with no movement is not a history');
	is($runway->{'pace'}, 0, 'and reads as a pace of nothing');
	ok(!defined $runway->{'runway_at'}, 'so no date is invented for the money running out');
}

# --- the floor is the accounts' own minimum --------------------------------
{
	my $now = ts(2026, 11, 15);
	my $bounds = Manager::accounting_runway_edges('month', $now, 1, 1);
	my $runway = Manager::accounting_runway_steps({
		unit => 'month', now => $now, edges => $bounds->{'edges'},
		opening => 700, reserve => 300,
		moves => [ { timestamp => ts(2026, 10, 10), total => -200, movement => 'expense' } ],
		bills => [], owed => [],
	});
	is($runway->{'balance'}, 500, 'the balance walks down from the opening');
	is($runway->{'available'}, 200, 'available is what is left above the floor');
	ok(defined $runway->{'runway_at'}, 'a burned pace still reaches a floor above zero');
	cmp_ok($runway->{'runway_at'}, '>', $now, 'and the date is ahead');
}

# --- an anchor re-states an account, as the ledger does --------------------
{
	my $now = ts(2026, 11, 15);
	my $bounds = Manager::accounting_runway_edges('month', $now, 1, 1);
	my $runway = Manager::accounting_runway_steps({
		unit => 'month', now => $now, edges => $bounds->{'edges'},
		opening => 1000, reserve => 0,
		moves => [ { timestamp => ts(2026, 10, 20), total => -100, movement => 'expense' } ],
		anchors => [ { timestamp => ts(2026, 10, 25), amount => 1250 } ],
		bills => [], owed => [],
	});
	is($runway->{'balance'}, 1250, 'the month closes at the anchor, not at the sum of the moves');
}

# --- the display, the partial, the chart and its click ---------------------
my $controller = read_file("$ROOT/lib/JawnOS/Controller/manager_budget.pm");
my $statement = read_file("$ROOT/templates/budget/statement.html.ep");
my $partial = read_file("$ROOT/templates/budget/runway.html.ep");
my $part = read_file("$ROOT/public/js/manager/budget/02_runway.js");
my $index = read_file("$ROOT/public/js/manager/budget.js");
my $css = read_file("$ROOT/public/css/manager.css");
my $universal = read_file("$ROOT/public/css/universal.css");
my $help = help_source();

like($controller, qr/\[ 'runway', &subs::ui\('Runway'\) \]/,
	'Runway is a choice in the display menu');
like($controller, qr/\$runway = &accounting_runway\(/,
	'the display reads the runway when it is chosen');
like($controller, qr/my \$period_start = \$c->param\('period_start'\);/,
	'a period named by a click is read from the request');
like($controller, qr/\$bt = \$period_start \+ 0;/,
	'and it wins over the scope for that render only');

like($statement, qr/include 'budget\/runway'/,
	'the runway is a partial of the statement, not more markup in it');
like($partial, qr/id="budget_runway_canvas"/, 'the runway draws on its own canvas');
like($controller, qr/lookback => \$settings->\{'runway_lookback'\}/,
	'the display reads the estimate window from the settings');
like($partial, qr/class="runway_lookback"/,
	'the view offers the estimate window beside the readings');
like($partial, qr/&subs::ui\('Estimate from'\)/, 'and names what it is for');
like($partial, qr/class="runway_unit/, 'the five readings are on screen');
like($partial, qr/&subs::ui\('Available now'\)/, 'the headline names the money available');
like($partial, qr/&subs::ui\('Money lasts'\)/, 'and how long it lasts');
like($partial, qr/&subs::ui\('Bills ahead'\)/, 'and the bills it is not adding twice');
like($partial, qr/not added twice/, 'and says so');
like($partial, qr/runway_key_estimate/, 'the estimate window is in the legend');

like($part, qr/function budgetRunwayWriter\(response\)/,
	'the chart is painted from the response the route rendered');
like($part, qr/\$\('#budget_runway_detail'\)\.html\(html\)\.show\(\)/,
	'a click shows the period in a panel under the chart');
like($part, qr/jawnosT\('Open this period'\)/,
	'and the panel offers the period as the window');
like($part, qr/budgetInit\(\{ display: 'statement', period: \{ start: start, end: end \} \}\)/,
	'which re-renders the Ledger on that window');
like($part, qr/settings\['runway_unit'\] = unit/,
	'a reading button changes the bucket and the view follows');
like($part, qr/settings\['runway_lookback'\] = lookback/,
	'and the estimate window is sent the same way');
like($part, qr/jawnosT\('estimate from'\)/,
	'the chart marks the window the pace is read from');
like($part, qr/bucket\.bill_rows/, 'the panel lists the bills it is not adding');

like($index, qr/budgetInit\(\{ period: \{ start: Math\.round\(stop\.start\), end: Math\.round\(stop\.end\) \} \}\)/,
	'a click on the statement chart opens the period it points at');
like($index, qr/ctx\.clearRect\(0, 0, wide, tall\)/,
	'the chart is cleared before it is drawn, so redraws do not stack');
like($index, qr/window\.devicePixelRatio/,
	'and is drawn at the screen’s own pixel ratio instead of stretched');
like($index, qr/getComputedStyle\(document\.body\)/,
	'the ink comes from the theme, not from black');
like($index, qr/function budgetTicks\(/, 'the balance axis is labelled in money');
like($index, qr/jawnosT\('Click to open this period'\)/,
	'the hover says what a click will do');
unlike($index, qr/console\.log/, 'and the chart no longer logs on every draw');

like($universal, qr/--runway-good:/, 'the two money directions are theme variables');
like($universal, qr/body\.dark_theme \{[^\n]*--runway-good:/,
	'with a dark-theme pair of their own');
like($css, qr/\.runway_canvas \{/, 'the runway canvas has a rule');
like($css, qr/\.runway_summary \{/, 'and so do its figures');
like($css, qr/#budget_account_information, #budget_runway_tip \{/,
	'both charts share one tooltip surface');

like($help, qr/Runway is the cash reading/,
	'the Accounting topic explains the Runway view');

# --- the spoken line carries the runway, not only the balance --------------
require "$ROOT/perl/gb/09_voice_actions_house.pl" unless defined &gb::_gb_money_when;
my ($runway_action) = grep {
	($_->{'app'} // '') eq 'budget' && ($_->{'do'} // '') eq 'runway'
} @gb::app_actions_fallback;
ok($runway_action && ref $runway_action->{'speech'} eq 'CODE',
	'the runway action carries a speech');
{
	my $now = ts(2026, 11, 15);
	my $say = $runway_action->{'speech'}->({
		runway => {
			held => 900, available => 600, reserve => 300, now => $now,
			runway_at => $now + 12.4 * 86400000, runway_days => 12.4,
		},
	}, {});
	like($say, qr/600\.00 available/, 'the speech leads with the available figure');
	like($say, qr/about 12 days/, 'and says how long the money lasts');
	like($say, qr/runs out [A-Z][a-z]+ \d+/, 'with the date it runs out');

	my $under = $runway_action->{'speech'}->({
		runway => {
			held => 200, available => 0, reserve => 200, now => $now,
			runway_at => $now - 1000, runway_days => -0.000001,
		},
	}, {});
	like($under, qr/already under your floor/,
		'a balance at or below the floor says so instead of naming a day');

	my $later = $runway_action->{'speech'}->({
		runway => {
			held => 800, available => 500, reserve => 300, now => $now,
			runway_at => $now + 6 * 3600000, runway_days => 0.25,
		},
	}, {});
	like($later, qr/runs out later today/, 'a runway under a day says today');
}

done_testing();
