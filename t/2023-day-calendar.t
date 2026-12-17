# tests-for: lib/JawnOS/Domain/Day.pm lib/JawnOS/Domain/Log.pm lib/JawnOS/Controller/manager_misc6.pm lib/JawnOS/Domain/Clock2.pm lib/JawnOS/Manager/Part14.pm public/js/manager/timelineprinter.js public/js/manager/calendarprinter.js public/js/manager/clockfaceprinter.js templates/appointment_details.html.ep templates/appointment_wrapper.html.ep templates/start_menu/start_menu.html.ep
# covers:    an all-day row is a date, not a session: the local midnight and the
#            midnight after it, stepped through the calendar (23 and 25 hours on
#            the DST days); birthdays and holidays grown one row a year, with a
#            29 February observing the 28th; idempotence, and a deleted row kept
#            gone by its tombstone. The three views and the details row carry the
#            day branch that draws it.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

# --- the date itself ---------------------------------------------------------

{
	my ($a, $b) = &subs::day_span(ts(2026, 6, 15, 12, 0, 0));
	is(ymd($a), '2026-06-15', 'an ordinary day begins at its own local midnight');
	is(ymd($b), '2026-06-16', 'and ends at the midnight after it');
	is(($b - $a), 24 * 3600 * 1000, 'an ordinary day is twenty-four hours');

	($a, $b) = &subs::day_span(ts(2026, 3, 8, 12, 0, 0));
	is(($b - $a), 23 * 3600 * 1000, 'the spring-forward day is twenty-three hours');
	is(ymd($a), '2026-03-08', 'it still begins and ends on its own dates');
	is(ymd($b), '2026-03-09', 'the next midnight is the next date');

	($a, $b) = &subs::day_span(ts(2026, 11, 1, 12, 0, 0));
	is(($b - $a), 25 * 3600 * 1000, 'the fall-back day is twenty-five hours');
	is(ymd($a), '2026-11-01', 'it still begins and ends on its own dates');
	is(ymd($b), '2026-11-02', 'the next midnight is the next date');
}

# --- the kind ---------------------------------------------------------------

ok(&subs::day_is({ type => 'day' }), 'a day row is a day');
ok(!&subs::day_is({ type => 'start' }), 'a session is not');
ok(!&subs::day_is(undef), 'and neither is nothing');
is(&subs::day_label({ app => 'holidays', item => 'Christmas Day' }), 'Christmas Day',
	'a day wears its own item');
is(&subs::day_label({ app => 'birthdays' }), 'Birthdays',
	'and falls back to the app name');
is(&subs::day_uuid('birthdays', 1000, 'Mom'), &subs::day_uuid('birthdays', 1000, 'Mom'),
	'the same app, date and name are one uuid');
isnt(&subs::day_uuid('birthdays', 1000, 'Mom'), &subs::day_uuid('birthdays', 1000, 'Dad'),
	'two names on one date are two rows');

# --- the generator ----------------------------------------------------------

my $from = ts(2026, 1, 1, 0, 0, 0);
my $to   = ts(2028, 1, 1, 0, 0, 0);

&subs::db_query('delete from settings where setting = ?', 'birthday');
&subs::db_query('delete from settings where app = ? and setting = ?', 'me', 'birthdays');
&subs::db_query('delete from settings where app = ? and setting = ?', '__president', 'holidays');
&subs::db_query("delete from appointments where app in ('birthdays','holidays')");
&subs::db_query("delete from sync_log where tbl = 'appointments'");
&subs::db_query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'birthdays', "Leap = February 29\nTheo = July 4", 'me', 'all', 'day-test-birthdays', $from);
undef $subs::day_checked_at;

my $made = &subs::day_rows_ensure(from => $from, to => $to);
cmp_ok($made, '>', 0, 'the pass writes the house calendars');

my $leap = &subs::db_query("select timestamp, stop_timestamp, duration, type, subtype, item from appointments where app = 'birthdays' and item = 'Leap' order by timestamp")->hashes;
is(scalar @{$leap}, 2, 'a 29 February birthday is written once a year');
is(ymd($leap->[0]->{'timestamp'}), '2026-02-28', 'a common year observes 28 February');
is(ymd($leap->[1]->{'timestamp'}), '2027-02-28', 'and so does the next');
is($leap->[0]->{'type'}, 'day', 'the row is a day');
is($leap->[0]->{'subtype'}, 'birthday', 'named a birthday');
is(ymd($leap->[0]->{'stop_timestamp'}), '2026-03-01', 'it ends at the midnight after');
is($leap->[0]->{'duration'}, $leap->[0]->{'timestamp'} - $leap->[0]->{'stop_timestamp'},
	'its length is the span, start - end');

my $theo = &subs::db_query("select timestamp, stop_timestamp from appointments where app = 'birthdays' and item = 'Theo' order by timestamp")->hashes;
is(scalar @{$theo}, 2, 'an ordinary birthday is written once a year too');
is(ymd($theo->[0]->{'timestamp'}), '2026-07-04', 'on its own day');
is(ymd($theo->[0]->{'stop_timestamp'}), '2026-07-05', 'and the midnight after');

my $holiday = &subs::db_query("select timestamp, type, subtype, item from appointments where app = 'holidays' and item = ?", 'Christmas Day')->hashes;
ok(scalar @{$holiday}, 'the built-in holidays are grown');
for my $h ( @{$holiday} ) {
	is($h->{'type'}, 'day', 'a holiday is a day');
	is($h->{'subtype'}, 'holiday', 'named a holiday');
	is(ymd($h->{'timestamp'}), substr(ymd($h->{'timestamp'}), 0, 4) . '-12-25',
		'and lands on Christmas Day');
}

# --- idempotence and deletion ----------------------------------------------

undef $subs::day_checked_at;
is(&subs::day_rows_ensure(from => $from, to => $to), 0, 'a second pass writes nothing new');

my $gone = &subs::db_query("select uuid from appointments where app = 'birthdays' and item = 'Leap' order by timestamp limit 1")->hashes->[0];
&subs::db_query('delete from appointments where uuid = ?', $gone->{'uuid'});
&subs::db_query('insert into sync_log (server_time, signatorial, tbl, app, uuid, scope) values (?,?,?,?,?,?)',
	$from, 'day-test', 'appointments', 'birthdays', $gone->{'uuid'}, 'appointments');
undef $subs::day_checked_at;
&subs::day_rows_ensure(from => $from, to => $to);
is(&subs::db_query('select count(*) as n from appointments where uuid = ?', $gone->{'uuid'})->hashes->[0]->{'n'},
	0, 'a deleted day stays deleted while its tombstone is known');

# --- a saved day becomes its own appointment -------------------------------
&subs::db_query("delete from appointments where uuid = ?", 'day-test-christmas-eve');
&subs::db_query("delete from appointments where app = 'christmas_eve'");
my ($christmas_start) = &subs::day_span(ts(2026, 12, 24, 0, 0, 0));
my (undef, $christmas_end) = &subs::day_span(ts(2026, 12, 24, 0, 0, 0));
&subs::db_insert('appointments', {
	app => 'calendar', type => 'day', subtype => 'event',
	timestamp => $christmas_start, stop_timestamp => $christmas_end,
	duration => $christmas_start - $christmas_end,
	item => 'Christmas Eve', uuid => 'day-test-christmas-eve',
	server_time => $from, device => 'test',
});
is(&subs::day_rows_rehome(), 1, 'a saved Calendar day is rehomed');
my $rehomed = &subs::db_query('select app, app_uuid, item from appointments where uuid = ?', 'day-test-christmas-eve')->hashes->[0];
is($rehomed->{'app'}, 'christmas_eve', 'the event name is the new app');
is($rehomed->{'item'}, 'Christmas Eve', 'and the display name is kept');
ok(defined $rehomed->{'app_uuid'} && length $rehomed->{'app_uuid'}, 'the construct uuid follows');
is(&subs::day_rows_rehome(), 0, 'a rehomed day is left alone');

# --- the views carry the day branch ----------------------------------------

my $timeline = read_file('public/js/manager/timelineprinter.js');
like($timeline, qr/l\['type'\] === 'day'/, 'the timeline knows a day row');
like($timeline, qr/formatted_item/, 'and labels it with its own item');

my $calendar = read_file('public/js/manager/calendarprinter.js');
like($calendar, qr/day_spots/, 'the calendar collects day bars');
like($calendar, qr/l\['type'\] === 'day'/, 'and knows a day row');

my $clockface = read_file('public/js/manager/clockfaceprinter.js');
like($clockface, qr/'is_day'/, 'the clockface knows a day row');
like($clockface, qr/formatted_item/, 'and labels it with its own item');

my $misc = read_file('lib/JawnOS/Controller/manager_misc6.pm');
like($misc, qr/day_rows_ensure/, 'the viewer grows the calendars before it reads them');
like($misc, qr/formatted_item/, 'and names a day with its own item');

my $log = read_file('lib/JawnOS/Domain/Log.pm');
like($log, qr/\(type = \? and/, 'the timeline query carries the day span');

my $clock = read_file('lib/JawnOS/Domain/Clock2.pm');
like($clock, qr/coalesce\(type,''\).*!=\s*'day'/, 'a day is not an app\'s next alarm');

my $details = read_file('templates/appointment_details.html.ep');
like($details, qr/All day/, 'the details row says All day instead of a length');

my $wrapper = read_file('templates/appointment_wrapper.html.ep');
my $extra_at = index($wrapper, 'extra_group_contents');
my $day_at = index($wrapper, 'type="day"');
ok($extra_at >= 0 && $day_at > $extra_at, 'the All day button lives in Extra');
like($wrapper, qr/calendar_event_row.*?Event name/ms, 'the event name sits below the buttons');

my $part14 = read_file('lib/JawnOS/Manager/Part14.pm');
like($part14, qr/its own appointment, named after the event/, 'the saved event becomes its own app');

my $start_menu = read_file('templates/start_menu/start_menu.html.ep');
like($start_menu, qr/eq 'day'.*?\$app->\{'item'\}/s, 'Upcoming names a day by its item');

done_testing();
