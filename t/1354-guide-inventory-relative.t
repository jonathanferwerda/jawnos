# tests-for: lib/JawnOS/Domain/GuideInventory.pm perl/gb/guide_tools.jawncode perl/gb/03_engines_and_tools.pl perl/gb/guide_tools_generated.pl
# covers:    the second hundred inventory questions: relative periods ("how
#           many hours of programming did I do three weeks ago" - scope 3last,
#           or the period words "three weeks ago" / "a fortnight ago" /
#           "in 2 weeks"), N-periods-ago lookups for weeks, days, months,
#           hours and minutes, anchored comparisons that state the difference
#           in the reading's own units ("how many more hours this week than
#           last week"), comparisons anchored at a past scope, last-N totals
#           and averages, future periods, and offsets anchored at a past
#           timestamp.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

# ------------------------------------------------------------ fixture DB
# Each app carries one row per period with a distinct duration/quantity/
# total/steps, so a relative answer identifies its own period: testing by
# the week, testingser by the day, email_test by the month, email_tester by
# the hour and minute.
my ($fh, $dbfile) = tempfile('jawnos-invrel-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);   # a Saturday; the week began Sunday November 1
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $set_n = 0;
sub setting {
	my ($app, $setting, $value, $subsetting) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, subsetting, uuid, server_time) values (?,?,?,?,?,?,?)',
		$setting, $value, $app, $device, $subsetting, 'set-' . $set_n, $now);
}
foreach my $app (qw(testing testingser email_test email_tester)) {
	setting($app, 'app_measures', '{"steps":{"type":"number"},"weight":{"type":"number","unit":"lb"}}');
	setting($app, 'measure_calc', 'average', 'weight');
	setting($app, 'unit', 'g');
}

my $row_n = 0;
sub appt {
	my ($app, $at, $duration_ms, $quantity, $total, $steps, $weight) = @_;
	$row_n++;
	my $measures = '';
	if (defined $steps) {
		$measures = '[{"steps":"' . $steps . '","weight":"' . $weight . '","ts":"' . $at . '","timestamp":"' . $at . '","uuid":"m' . $row_n . '"}]';
	}
	$db->query(
		'insert into appointments (uuid, app, model, type, timestamp, duration, total, quantity, amount, unit, measures, server_time, source) values (?,?,?,?,?,?,?,?,?,?,?,?,?)',
		'invrel-' . $row_n, $app, '', 'stop', $at, $duration_ms, $total, $quantity, $total, 'g', $measures, $at, '',
	);
}
my $H = 3600000;

# testing by the week: 6 weeks ago .. next week, Sundays at 10:00 (plus today).
appt('testing', ts(2026, 9, 20, 10), -1 * $H, 1, 10, 1000, 210);
appt('testing', ts(2026, 9, 27, 10), -2 * $H, 2, 20, 2000, 200);
appt('testing', ts(2026, 10, 4, 10), -3 * $H, 3, 30, 3000, 190);
appt('testing', ts(2026, 10, 11, 10), -4 * $H, 4, 40, 4000, 180);
appt('testing', ts(2026, 10, 18, 10), -5 * $H, 5, 50, 5000, 170);
appt('testing', ts(2026, 10, 25, 10), -6 * $H, 6, 60, 6000, 160);
appt('testing', ts(2026, 11, 1, 10), -7 * $H, 7, 70, 7000, 150);
appt('testing', ts(2026, 11, 7, 9), -1 * $H, 1, 10, 100, 140);
appt('testing', ts(2026, 11, 8, 10), -9 * $H, 9, 90, 9000, 130);

# testingser by the day: 8 days ago (older is bigger) .. tomorrow.
appt('testingser', ts(2026, 10, 30, 10), -9 * $H, 9, 90, 9000, 150);
appt('testingser', ts(2026, 10, 31, 10), -8 * $H, 8, 80, 8000, 150);
appt('testingser', ts(2026, 11, 1, 10), -7 * $H, 7, 70, 7000, 150);
appt('testingser', ts(2026, 11, 2, 10), -6 * $H, 6, 60, 6000, 150);
appt('testingser', ts(2026, 11, 3, 10), -5 * $H, 5, 50, 5000, 150);
appt('testingser', ts(2026, 11, 4, 10), -4 * $H, 4, 40, 4000, 150);
appt('testingser', ts(2026, 11, 5, 10), -3 * $H, 3, 30, 3000, 150);
appt('testingser', ts(2026, 11, 6, 10), -2 * $H, 2, 20, 2000, 150);
appt('testingser', ts(2026, 11, 7, 9), -1 * $H, 1, 10, 1000, 150);
appt('testingser', ts(2026, 11, 8, 10), -10 * $H, 10, 100, 10000, 150);

# email_test by the month: last December, May .. next month.
appt('email_test', ts(2025, 12, 10, 10), -12 * $H, 12, 120, 12000, 220);
appt('email_test', ts(2026, 5, 10, 10), -1 * $H, 1, 10, 1000, 210);
appt('email_test', ts(2026, 6, 10, 10), -2 * $H, 2, 20, 2000, 200);
appt('email_test', ts(2026, 7, 10, 10), -3 * $H, 3, 30, 3000, 190);
appt('email_test', ts(2026, 8, 10, 10), -4 * $H, 4, 40, 4000, 180);
appt('email_test', ts(2026, 9, 10, 10), -5 * $H, 5, 50, 5000, 170);
appt('email_test', ts(2026, 10, 10, 10), -6 * $H, 6, 60, 6000, 160);
appt('email_test', ts(2026, 11, 1, 10), -7 * $H, 7, 70, 7000, 150);
appt('email_test', ts(2026, 12, 10, 10), -8 * $H, 8, 80, 8000, 140);

# email_tester by the hour and minute today.
appt('email_tester', ts(2026, 11, 7, 8),  -50 * 60000, 5, 50, 5000, 150);
appt('email_tester', ts(2026, 11, 7, 9),  -40 * 60000, 4, 40, 4000, 140);
appt('email_tester', ts(2026, 11, 7, 10), -30 * 60000, 3, 30, 3000, 130);
appt('email_tester', ts(2026, 11, 7, 11), -20 * 60000, 2, 20, 2000, 120);
appt('email_tester', ts(2026, 11, 7, 11, 57), -60000, '', '', undef, undef);
appt('email_tester', ts(2026, 11, 7, 11, 58), -60000, '', '', undef, undef);
appt('email_tester', ts(2026, 11, 7, 11, 59), -60000, '', '', undef, undef);
appt('email_tester', ts(2026, 11, 7, 12, 0), -60000, '', '', undef, undef);
appt('email_tester', ts(2026, 11, 7, 13), -1 * $H, 6, 60, 6000, 110);

# ------------------------------------------------------------ the second hundred
sub qa {
	my ($app, $extra) = @_;
	return { app => $app, timestamp => $now, mode => 'statistic', %{ $extra } };
}

my @vectors = (
	# N weeks ago: duration (1-7, the first is the question that prompted these)
	[ 'How many hours of programming did I do three weeks ago?', qa('testing', { display => 'duration', length => 'week', scope => '3last' }), qr/3 weeks ago time totals 4h/ ],
	[ 'How many hours of programming did I do last week?', qa('testing', { display => 'duration', length => 'week', scope => 'last' }), qr/last week time totals 6h/ ],
	[ 'How many hours of programming did I do two weeks ago?', qa('testing', { display => 'duration', length => 'week', scope => '2last' }), qr/2 weeks ago time totals 5h/ ],
	[ 'How many hours of programming did I do four weeks ago?', qa('testing', { display => 'duration', length => 'week', scope => '4last' }), qr/4 weeks ago time totals 3h/ ],
	[ 'How many hours of programming did I do five weeks ago?', qa('testing', { display => 'duration', length => 'week', scope => '5last' }), qr/5 weeks ago time totals 2h/ ],
	[ 'How many hours of programming did I do six weeks ago?', qa('testing', { display => 'duration', length => 'week', scope => '6last' }), qr/6 weeks ago time totals 1h/ ],
	[ 'How many hours of programming have I done this week?', qa('testing', { display => 'duration', length => 'week', scope => 'this' }), qr/this week time totals 8h/ ],
	# N days ago: duration (8-14)
	[ 'How much testingser time yesterday?', qa('testingser', { display => 'duration', length => 'day', scope => 'last' }), qr/last day time totals 2h/ ],
	[ 'How much testingser time two days ago?', qa('testingser', { display => 'duration', length => 'day', scope => '2last' }), qr/2 days ago time totals 3h/ ],
	[ 'How much testingser time three days ago?', qa('testingser', { display => 'duration', length => 'day', scope => '3last' }), qr/3 days ago time totals 4h/ ],
	[ 'How much testingser time four days ago?', qa('testingser', { display => 'duration', length => 'day', scope => '4last' }), qr/4 days ago time totals 5h/ ],
	[ 'How much testingser time five days ago?', qa('testingser', { display => 'duration', length => 'day', scope => '5last' }), qr/5 days ago time totals 6h/ ],
	[ 'How much testingser time six days ago?', qa('testingser', { display => 'duration', length => 'day', scope => '6last' }), qr/6 days ago time totals 7h/ ],
	[ 'How much testingser time seven days ago?', qa('testingser', { display => 'duration', length => 'day', scope => '7last' }), qr/7 days ago time totals 8h/ ],
	# N months ago: duration (15-21)
	[ 'How much email_test time last month?', qa('email_test', { display => 'duration', length => 'month', scope => 'last' }), qr/last month time totals 6h/ ],
	[ 'How much email_test time two months ago?', qa('email_test', { display => 'duration', length => 'month', scope => '2last' }), qr/2 months ago time totals 5h/ ],
	[ 'How much email_test time three months ago?', qa('email_test', { display => 'duration', length => 'month', scope => '3last' }), qr/3 months ago time totals 4h/ ],
	[ 'How much email_test time four months ago?', qa('email_test', { display => 'duration', length => 'month', scope => '4last' }), qr/4 months ago time totals 3h/ ],
	[ 'How much email_test time five months ago?', qa('email_test', { display => 'duration', length => 'month', scope => '5last' }), qr/5 months ago time totals 2h/ ],
	[ 'How much email_test time six months ago?', qa('email_test', { display => 'duration', length => 'month', scope => '6last' }), qr/6 months ago time totals 1h/ ],
	[ 'How much email_test time this month?', qa('email_test', { display => 'duration', length => 'month', scope => 'this' }), qr/this month time totals 7h/ ],
	# N hours ago: duration (22-25)
	[ 'How much email_tester time last hour?', qa('email_tester', { display => 'duration', length => 'hour', scope => 'last' }), qr/last hour time totals 23m/ ],
	[ 'How much email_tester time two hours ago?', qa('email_tester', { display => 'duration', length => 'hour', scope => '2last' }), qr/2 hours ago time totals 30m/ ],
	[ 'How much email_tester time three hours ago?', qa('email_tester', { display => 'duration', length => 'hour', scope => '3last' }), qr/3 hours ago time totals 40m/ ],
	[ 'How much email_tester time four hours ago?', qa('email_tester', { display => 'duration', length => 'hour', scope => '4last' }), qr/4 hours ago time totals 50m/ ],
	# the period words themselves (26-35)
	[ 'How many hours of programming did I do three weeks ago? (period words)', qa('testing', { display => 'duration', period => 'three weeks ago' }), qr/3 weeks ago time totals 4h/ ],
	[ 'How many steps two weeks ago?', qa('testing', { display => 'steps', period => '2 weeks ago' }), qr/2 weeks ago steps totals 5000/ ],
	[ 'How much quantity five days ago?', qa('testingser', { display => 'quantity', period => 'five days ago' }), qr/5 days ago quantity totals 6 g/ ],
	[ 'What did email_test total three months ago?', qa('email_test', { display => 'total', period => '3 months ago' }), qr/3 months ago total totals \$40\.00/ ],
	[ 'How much email_tester time four hours ago? (period words)', qa('email_tester', { display => 'duration', period => 'four hours ago' }), qr/4 hours ago time totals 50m/ ],
	[ 'How many steps two days ago?', qa('testingser', { display => 'steps', period => '2 days ago' }), qr/2 days ago steps totals 3000/ ],
	[ 'How many hours of programming did I do one week ago?', qa('testing', { display => 'duration', period => 'one week ago' }), qr/last week time totals 6h/ ],
	[ 'How much testingser time ten days ago?', qa('testingser', { display => 'duration', period => 'ten days ago' }), qr/nothing recorded 10 days ago/ ],
	[ 'How many hours of programming did I do a fortnight ago?', qa('testing', { display => 'duration', period => 'a fortnight ago' }), qr/2 weeks ago time totals 5h/ ],
	[ 'How many hours of programming will I do in two weeks?', qa('testing', { display => 'duration', period => 'in 2 weeks' }), qr/nothing recorded in 2 weeks/ ],
	# N minutes ago (36-38)
	[ 'How much email_tester time three minutes ago?', qa('email_tester', { display => 'duration', length => 'minute', scope => '3last' }), qr/3 minutes ago time totals 1m/ ],
	[ 'How much email_tester time two minutes ago?', qa('email_tester', { display => 'duration', length => 'minute', scope => '2last' }), qr/2 minutes ago time totals 1m/ ],
	[ 'How much email_tester time last minute?', qa('email_tester', { display => 'duration', length => 'minute', scope => 'last' }), qr/last minute time totals 1m/ ],
	# weeks ago in other readings (39-45)
	[ 'How many steps three weeks ago?', qa('testing', { display => 'steps', length => 'week', scope => '3last' }), qr/3 weeks ago steps totals 4000/ ],
	[ 'How many steps five weeks ago?', qa('testing', { display => 'steps', length => 'week', scope => '5last' }), qr/5 weeks ago steps totals 2000/ ],
	[ 'What did testing total two weeks ago?', qa('testing', { display => 'total', length => 'week', scope => '2last' }), qr/2 weeks ago total totals \$50\.00/ ],
	[ 'What did testing total four weeks ago?', qa('testing', { display => 'total', length => 'week', scope => '4last' }), qr/4 weeks ago total totals \$30\.00/ ],
	[ 'How much quantity three weeks ago?', qa('testing', { display => 'quantity', length => 'week', scope => '3last' }), qr/3 weeks ago quantity totals 4 g/ ],
	[ 'How much quantity six weeks ago?', qa('testing', { display => 'quantity', length => 'week', scope => '6last' }), qr/6 weeks ago quantity totals 1 g/ ],
	[ 'What was my average weight two weeks ago?', qa('testing', { display => 'weight', length => 'week', scope => '2last' }), qr/averages 170 lb/ ],
	# days and months ago in other readings (46-52)
	[ 'How many steps four days ago?', qa('testingser', { display => 'steps', length => 'day', scope => '4last' }), qr/4 days ago steps totals 5000/ ],
	[ 'What did testingser total six days ago?', qa('testingser', { display => 'total', length => 'day', scope => '6last' }), qr/6 days ago total totals \$70\.00/ ],
	[ 'How much quantity two days ago?', qa('testingser', { display => 'quantity', length => 'day', scope => '2last' }), qr/2 days ago quantity totals 3 g/ ],
	[ 'How many steps three months ago?', qa('email_test', { display => 'steps', length => 'month', scope => '3last' }), qr/3 months ago steps totals 4000/ ],
	[ 'What did email_test total five months ago?', qa('email_test', { display => 'total', length => 'month', scope => '5last' }), qr/5 months ago total totals \$20\.00/ ],
	[ 'How much quantity six months ago?', qa('email_test', { display => 'quantity', length => 'month', scope => '6last' }), qr/6 months ago quantity totals 1 g/ ],
	[ 'How many steps three hours ago?', qa('email_tester', { display => 'steps', length => 'hour', scope => '3last' }), qr/3 hours ago steps totals 4000/ ],
	# this period against last, difference stated (53-62)
	[ 'Compare this week to last week: how many more hours of programming did I do?', qa('testing', { mode => 'compare', display => 'duration', length => 'week' }), qr/this week time is 8h vs 6h last week, up 33% \(2h more\)/ ],
	[ 'Compare today to yesterday: how much less testingser time?', qa('testingser', { mode => 'compare', display => 'duration', length => 'day' }), qr/down 50% \(1h less\)/ ],
	[ 'Compare this month to last month: how much more email_test time?', qa('email_test', { mode => 'compare', display => 'duration', length => 'month' }), qr/up 17% \(1h more\)/ ],
	[ 'Compare my steps this week with last week.', qa('testing', { mode => 'compare', display => 'steps', length => 'week' }), qr/up 18% \(1100 more\)/ ],
	[ 'Compare my testing total this week with last week.', qa('testing', { mode => 'compare', display => 'total', length => 'week' }), qr/\$20\.00 more/ ],
	[ 'Compare my quantity today with yesterday.', qa('testingser', { mode => 'compare', display => 'quantity', length => 'day' }), qr/\(1 g less\)/ ],
	[ 'Compare my email_test total this month with last month.', qa('email_test', { mode => 'compare', display => 'total', length => 'month' }), qr/\$10\.00 more/ ],
	[ 'Compare my email_tester time this hour with last hour.', qa('email_tester', { mode => 'compare', display => 'duration', length => 'hour' }), qr/down 96% \(22m less\)/ ],
	[ 'Compare my testing records this week with last week.', qa('testing', { mode => 'compare', display => 'occurences', length => 'week' }), qr/up 100% \(1 more\)/ ],
	[ 'Compare my testingser steps today with yesterday.', qa('testingser', { mode => 'compare', display => 'steps', length => 'day' }), qr/down 50% \(1000 less\)/ ],
	# anchored at a past scope (63-72)
	[ 'Compare last week with the week before it: how many more hours?', qa('testing', { mode => 'compare', display => 'duration', length => 'week', scope => 'last' }), qr/last week time is 6h vs 5h 2 weeks ago, up 20% \(1h more\)/ ],
	[ 'Compare three weeks ago with four weeks ago.', qa('testing', { mode => 'compare', display => 'duration', length => 'week', scope => '3last' }), qr/3 weeks ago time is 4h vs 3h 4 weeks ago, up 33% \(1h more\)/ ],
	[ 'Compare five weeks ago with six weeks ago.', qa('testing', { mode => 'compare', display => 'duration', length => 'week', scope => '5last' }), qr/up 100% \(1h more\)/ ],
	[ 'Compare three days ago with four days ago.', qa('testingser', { mode => 'compare', display => 'duration', length => 'day', scope => '3last' }), qr/down 20% \(1h less\)/ ],
	[ 'Compare six days ago with seven days ago.', qa('testingser', { mode => 'compare', display => 'duration', length => 'day', scope => '6last' }), qr/down 1[23]% \(1h less\)/ ],
	[ 'Compare two months ago with three months ago.', qa('email_test', { mode => 'compare', display => 'duration', length => 'month', scope => '2last' }), qr/up 25% \(1h more\)/ ],
	[ 'Compare six months ago with seven months ago.', qa('email_test', { mode => 'compare', display => 'duration', length => 'month', scope => '6last' }), qr/6 months ago time is 1h; 7 months ago had nothing recorded/ ],
	[ 'Compare my steps two weeks ago with three weeks ago.', qa('testing', { mode => 'compare', display => 'steps', length => 'week', scope => '2last' }), qr/up 25% \(1000 more\)/ ],
	[ 'Compare my total four days ago with five days ago.', qa('testingser', { mode => 'compare', display => 'total', length => 'day', scope => '4last' }), qr/down 17% \(\$10\.00 less\)/ ],
	[ 'Compare next week with this week.', qa('testing', { mode => 'compare', display => 'duration', length => 'week', scope => 'next' }), qr/next week time is 9h vs 8h this week, up 1[23]% \(1h more\)/ ],
	# the last N periods in total or on average (73-82)
	[ 'How much testing time in the last three weeks in total?', qa('testing', { display => 'duration', length => 'week', scope => 'total', count => 3 }), qr/over the last 3 weeks \(including this one\) totals 19h/ ],
	[ 'What is my average testing time per week over the last four weeks?', qa('testing', { display => 'duration', length => 'week', scope => 'average', count => 4 }), qr/averages 5h 45m of time per week/ ],
	[ 'How much testingser time in the last seven days in total?', qa('testingser', { display => 'duration', length => 'day', scope => 'total', count => 7 }), qr/totals 1d 4h/ ],
	[ 'What is my average testingser time per day over the last week?', qa('testingser', { display => 'duration', length => 'day', scope => 'average', count => 7 }), qr/averages 4h of time per day/ ],
	[ 'How much email_test time in the last six months in total?', qa('email_test', { display => 'duration', length => 'month', scope => 'total', count => 6 }), qr/totals 1d 3h/ ],
	[ 'What is my average email_test time per month over the last six months?', qa('email_test', { display => 'duration', length => 'month', scope => 'average', count => 6 }), qr/averages 4h 30m/ ],
	[ 'How many steps in the last three weeks in total?', qa('testing', { display => 'steps', length => 'week', scope => 'total', count => 3 }), qr/totals 18100/ ],
	[ 'What is my average quantity per week over the last three weeks?', qa('testing', { display => 'quantity', length => 'week', scope => 'average', count => 3 }), qr/averages 6\.33 g/ ],
	[ 'What did testingser total over the last three days?', qa('testingser', { display => 'total', length => 'day', scope => 'total', count => 3 }), qr/totals \$60\.00/ ],
	[ 'How much email_tester time in the last four hours in total?', qa('email_tester', { display => 'duration', length => 'hour', scope => 'total', count => 4 }), qr/totals 1h 34m/ ],
	# future periods (83-88)
	[ 'How much testing time next week?', qa('testing', { display => 'duration', length => 'week', scope => 'next' }), qr/next week time totals 9h/ ],
	[ 'How much testingser time tomorrow?', qa('testingser', { display => 'duration', length => 'day', scope => 'next' }), qr/next day time totals 10h/ ],
	[ 'How much email_test time next month?', qa('email_test', { display => 'duration', length => 'month', scope => 'next' }), qr/next month time totals 8h/ ],
	[ 'How much testing time in two weeks?', qa('testing', { display => 'duration', length => 'week', scope => '2next' }), qr/nothing recorded in 2 weeks/ ],
	[ 'How many steps tomorrow?', qa('testingser', { display => 'steps', length => 'day', scope => 'next' }), qr/steps totals 10000/ ],
	[ 'How much email_tester time next hour?', qa('email_tester', { display => 'duration', length => 'hour', scope => 'next' }), qr/next hour time totals 1h/ ],
	# anchored at a past moment (89-92)
	[ 'As of November 1, how much testing time the week before?', qa('testing', { display => 'duration', length => 'week', scope => 'last', timestamp => ts(2026, 11, 1, 12) }), qr/last week time totals 6h/ ],
	[ 'As of November 1, how much testing time three weeks ago?', qa('testing', { display => 'duration', length => 'week', scope => '3last', timestamp => ts(2026, 11, 1, 12) }), qr/3 weeks ago time totals 4h/ ],
	[ 'As of November 3, how much testingser time two days ago?', qa('testingser', { display => 'duration', length => 'day', scope => '2last', timestamp => ts(2026, 11, 3, 12) }), qr/2 days ago time totals 7h/ ],
	[ 'As of mid-September, how much email_test time three months ago?', qa('email_test', { display => 'duration', length => 'month', scope => '3last', timestamp => ts(2026, 9, 15, 12) }), qr/3 months ago time totals 2h/ ],
	# relative periods under other calcs (93-96)
	[ 'What was my biggest steps reading three weeks ago?', qa('testing', { display => 'steps', calc => 'high', length => 'week', scope => '3last' }), qr/3 weeks ago steps tops at 4000/ ],
	[ 'What was my smallest quantity four days ago?', qa('testingser', { display => 'quantity', calc => 'low', length => 'day', scope => '4last' }), qr/bottoms at 5 g/ ],
	[ 'What was my average weight two months ago?', qa('email_test', { display => 'weight', calc => 'average', length => 'month', scope => '2last' }), qr/averages 170 lb/ ],
	[ 'What was my average session four weeks ago?', qa('testing', { display => 'duration', calc => 'average', length => 'week', scope => '4last' }), qr/averages 3h/ ],
	# edges (97-100)
	[ 'How much testing time ten weeks ago?', qa('testing', { display => 'duration', length => 'week', scope => '10last' }), qr/nothing recorded 10 weeks ago/ ],
	[ 'How much email_test time twelve months ago?', qa('email_test', { display => 'duration', length => 'month', scope => '12last' }), qr/nothing recorded 12 months ago/ ],
	[ 'How many hours of programming did I do a week ago?', qa('testing', { display => 'duration', period => 'a week ago' }), qr/last week time totals 6h/ ],
	[ 'Compare five minutes ago with six minutes ago.', qa('email_tester', { mode => 'compare', display => 'duration', length => 'minute', scope => '5last' }), qr/has nothing recorded 5 minutes ago or 6 minutes ago/ ],
);

is(scalar @vectors, 100, 'the second list holds exactly one hundred questions');
foreach my $vector (@vectors) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_inventory_answer($args);
	ok($r && $r->{'ok'}, "$question (answered)");
	like($r->{'speech'} // '', $expect, $question);
}

# ------------------------------------------------------------ the words carry the new shapes
require './perl/gb/03_engines_and_tools.pl';
my ($tool) = grep { ($_->{'name'} // '') eq 'inventory_query' } @gb::guide_tools;
ok($tool, 'inventory_query is still declared');
like($tool->{'desc'} // '', qr/3last for three periods ago/, 'its words teach the relative scopes');
like($tool->{'desc'} // '', qr/stating the difference/, 'and that a compare states the difference');
like($tool->{'desc'} // '', qr/three weeks ago/, 'and the period words for them');

done_testing();
