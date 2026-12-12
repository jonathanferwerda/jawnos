#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/LifeVoice.pm lib/JawnOS/Domain/Loader.pm perl/gb/09_voice_actions_house.pl lib/JawnOS/Controller/manager_misc6.pm lib/JawnOS/Controller/manager_misc.pm lib/JawnOS/Controller/manager_budget2.pm lib/JawnOS/Controller/manager_people2.pm lib/JawnOS/Routes/manager_misc6.pm lib/JawnOS/Routes/manager_misc.pm lib/JawnOS/Routes/manager_budget2.pm lib/JawnOS/Routes/manager_people2.pm perl/help/topics_people.pl
# covers:    The wave-3 home-life resolver: a natural-speech paraphrase matrix
#           over notes delete and categories, a repeating reminder (a weekday, a
#           clock time, several weekdays, a horizon and a silent flag), sleep
#           this week, the step goal on a named day, the last blood-pressure
#           reading, a grocery budget's remainder, the rent due date, free/busy on
#           a weekday hour and the birthdays in a window. Each row accepts two or
#           three phrasings and declines an ambiguous or empty answer, so the
#           Guide keeps the turn. The free/busy overlap math and the birthday
#           window are pinned directly, a note delete is a staged write, and the
#           app-action rows and JSON routes the model path uses are present.
use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::Collection;
use JawnOSTest;
use Time::Local qw(timelocal);
use Mojo::JSON qw(encode_json decode_json);
use File::Slurp qw(read_file);

require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';
require 'JawnOS/Domain/LifeVoice.pm';

{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) } }

# A fixed clock: Tuesday, December 2 2025 at 15:00 UTC. The suite pins TZ=UTC.
my $now       = timelocal(0, 0, 15, 2, 11, 125) * 1000;
my $yday      = timelocal(0, 0, 12, 1, 11, 125) * 1000;
my $thu_2pm   = timelocal(0, 0, 14, 4, 11, 125) * 1000;
my $thu_330   = timelocal(0, 0, 15, 4, 11, 125) * 1000 + 30 * 60000;

local *subs::rightNow = sub { return $now };
# These fixtures are pinned to UTC; the house-zone day boundary is covered by
# t/601-day-boundary-zone.t. Load Clock first so its own definition cannot
# replace this stub when the loader reaches it.
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };
local *subs::format_name = sub {
	my $s = shift // '';
	$s =~ s/_/ /g;
	return join ' ', map { ucfirst } grep { length } split / /, $s;
};
local *Manager::help_app_visible = sub { return 1 };
local *subs::price_formatter = sub { return sprintf('%.2f', $_[0] // 0) };

# The app-action bridge: a write is held for the next "yes" and the call is
# recorded so the test can see exactly what the resolver proposed.
my @calls;
local *subs::controller_builder = sub { return bless {}, 'FakeController' };
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, {
		app => $action->{'app'}, do => $action->{'do'},
		params => { %{ $action->{'params'} || {} } }, opts => $opts,
	};
	return {
		ok => 0, confirm => 1, staged => 'staged-test',
		speech => 'I can do that. Confirm it and I will. Say yes to confirm.',
	};
};

sub answer_life { return &subs::voice_life_answer($_[0], { chip_id => 'device123' }) }

# ---------------------------------------------------------------- notes fixtures
my @NOTES = (
	{ uuid => 'n1', text => 'The roof needs new shingles', category => 'errands', status => 'open', app => 'notes', timestamp => $now - 1000 },
	{ uuid => 'n2', text => 'Pick up the parcel',          category => 'errands', status => 'open', app => 'notes', timestamp => $now - 2000 },
	{ uuid => 'n3', text => 'Roof quote from the builder', category => 'journal', status => 'open', app => 'notes', timestamp => $now - 3000 },
);
my @CATS = (
	{ code => 'uncategorized', label => 'Uncategorized', target => '', open_label => '', default_label => 'Uncategorized', custom => 0 },
	{ code => 'journal',       label => 'Journal',       target => '', open_label => '', default_label => 'Journal',       custom => 0 },
	{ code => 'errands',       label => 'Errands',       target => '', open_label => '', default_label => '',              custom => 1 },
);
my @NOTES_LIVE = @NOTES;
local *subs::notes_category_list = sub { return [ map { { %$_ } } @CATS ] };
local *subs::notes_category_rows = sub { return [ map { { %$_ } } @NOTES_LIVE ] };

# ---------------------------------------------------------------- measure fixtures
my @MEASURES = (
	{ key => 'sleep',  value => '7',      ts => $now },
	{ key => 'sleep',  value => '8',      ts => $now - 1 * 86400000 },
	{ key => 'sleep',  value => '6.5',    ts => $now - 2 * 86400000 },
	{ key => 'blood_pressure', value => '118/76', ts => $now - 5 * 86400000 },
	{ key => 'steps',  value => '8400',   ts => $yday },
);
my %MEASURE_KEY = (sleep => 'sleep', 'blood pressure' => 'blood_pressure', 'blood_pressure' => 'blood_pressure', steps => 'steps', weight => 'weight');
my %MEASURE_UNIT = (sleep => 'hours', blood_pressure => '', steps => 'steps', weight => 'lb');
my @MEASURES_LIVE = @MEASURES;
local *subs::_voice_funnel_measure_key = sub {
	my ($app, $words) = @_;
	my $w = lc($words // '');
	$w =~ s/^\s+|\s+$//g;
	return $MEASURE_KEY{$w} // '';
};
local *subs::_voice_funnel_measure_unit = sub {
	my ($app, $key) = @_;
	return $MEASURE_UNIT{$key} // '';
};
local *subs::_voice_funnel_measure_entries = sub {
	my ($app, $from, $to) = @_;
	my @out = grep {
		(!defined $from || $_->{'ts'} >= $from) && (!defined $to || $_->{'ts'} < $to)
	} @MEASURES_LIVE;
	return [ map { { %$_ } } @out ];
};

# ---------------------------------------------------------------- db fixtures
my @BUDGET_APPS = ( { app => 'grocery' }, { app => 'fuel' } );
my @APPTS;
my %SETTINGS = (
	'me:my_name' => 'jon_ferwerda',
	'jon_ferwerda:budget' => '8000steps/day',
	'grocery:budget' => '$150/1week',
	'fuel:budget' => '$60/1month',
);
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	my $rows = $sql =~ /from\s+settings/ ? [ @BUDGET_APPS ]
		: $sql =~ /from\s+appointments/ ? [ @APPTS ]
		: [];
	return bless { rows => $rows }, 'FakeQuery';
};
local *subs::setting_grabber = sub {
	my ($q) = @_;
	my $key = ($q->{'app'} // '') . ':' . ($q->{'setting'} // '');
	return $SETTINGS{$key} // '';
};

# ---------------------------------------------------------------- matrix runner
sub matrix {
	my ($label, $runner, $cases) = @_;
	foreach my $case ( @{$cases} ) {
		my ($text, $expect, $speech_re) = @{$case};
		my $r = $runner->($text);
		if (!defined $expect) {
			ok(!defined $r, $label . ' declines: "' . $text . '"');
			next;
		}
		ok($r && $r->{'handled'}, $label . ' answers: "' . $text . '"');
		is($r->{'kind'}, $expect, $label . ' names ' . $expect . ': "' . $text . '"');
		like($r->{'speech'} // '', $speech_re, $label . ' speech: "' . $text . '"') if defined $speech_re;
	}
}

# ============================================================ 132 delete a note
{
	@NOTES_LIVE = @NOTES;
	@calls = ();
	my $r = answer_life('delete that note');
	ok($r && $r->{'handled'}, 'a note delete is proposed');
	is($r->{'kind'}, 'note_delete', 'the delete names its kind');
	like($r->{'speech'}, qr/Say yes/, 'a write asks for confirmation');
	is($calls[-1]->{'app'}, 'notes', 'the Notes app action is used');
	is($calls[-1]->{'do'}, 'delete', 'the delete action is named');
	my $uuids = decode_json($calls[-1]->{'params'}->{'uuids'} // '[]');
	is_deeply($uuids, ['n1'], 'the newest note is the one proposed');

	@calls = ();
	my $by_topic = answer_life('delete the note about the parcel');
	ok($by_topic && $by_topic->{'handled'}, 'a delete by topic is proposed');
	is_deeply(decode_json($calls[-1]->{'params'}->{'uuids'} // '[]'), ['n2'], 'the matching note is proposed');

	ok(defined answer_life('throw away that note'), 'throw away that note is understood');
	ok(defined answer_life('remove my last note'), 'remove my last note is understood');

	ok(!defined answer_life('delete the note about the roof'), 'two matching notes are ambiguous');
	@NOTES_LIVE = ();
	ok(!defined answer_life('delete that note'), 'no notes at all is a decline');
	@NOTES_LIVE = @NOTES;
}

# ============================================================ 133 notes by category
{
	@NOTES_LIVE = @NOTES;
	matrix('notes/category', \&answer_life, [
		[ 'what notes are in errands', 'note_category', qr/2 Errands notes/ ],
		[ 'show my errands notes',     'note_category', qr/2 Errands notes/ ],
		[ 'what did i file under errands', 'note_category', qr/roof needs new shingles/ ],
	]);
	my $r = &subs::life_notes_category('errands');
	ok($r->{'ok'}, 'the category reader answers');
	is($r->{'count'}, 2, 'the category count is the two errands notes');
	is($r->{'code'}, 'errands', 'the category code is named');
	ok(!defined answer_life('what notes are in garden'), 'an unknown category declines');
	@NOTES_LIVE = ();
	ok(!defined answer_life('what notes are in errands'), 'an empty category declines');
	@NOTES_LIVE = @NOTES;
}

# ============================================================ 134 category list
{
	matrix('notes/categories', \&answer_life, [
		[ 'show my note categories', 'note_categories', qr/Journal/ ],
		[ q{what note categories do i have}, 'note_categories', qr/Errands/ ],
		[ 'what are my note folders called', 'note_categories', qr/Uncategorized/ ],
	]);
	my $r = &subs::life_note_categories();
	ok($r->{'ok'}, 'the category list answers');
	is($r->{'count'}, 3, 'every configured category is named');
}

# ============================================================ 137 repeating reminder
{
	@calls = ();
	my $r = answer_life('remind me every sunday to water the plants');
	ok($r && $r->{'handled'}, 'a weekly reminder is proposed');
	is($r->{'kind'}, 'reminder', 'the reminder names its kind');
	like($r->{'speech'}, qr/every Sunday at 9am/, 'the day and hour are spoken');
	is($calls[-1]->{'app'}, 'clock', 'the reminder app action is used');
	is($calls[-1]->{'do'}, 'repeat', 'the repeating action is named');
	is($calls[-1]->{'params'}->{'schedule'}, 'every sunday', 'the recurrence reaches the action');
	is($calls[-1]->{'params'}->{'text'}, 'water the plants', 'the reminder words reach the action');
	my @s = localtime(int($calls[-1]->{'params'}->{'start'} / 1000));
	is($s[6], 0, 'the first occurrence is a Sunday');
	is($s[2], 9, 'the first occurrence is nine in the morning');

	ok(defined answer_life('remind me sundays about the plants'), 'a plural weekday is understood');
	ok(defined answer_life('every sunday, remind me to water the plants'), 'a leading every Sunday is understood');
	ok(defined answer_life('set a weekly reminder to water the plants'), 'a weekly reminder is understood');

	@calls = ();
	my $seven = answer_life('remind me to take out the garbage every Tuesday at 7pm');
	ok($seven && $seven->{'handled'}, 'a weekday with a clock time is understood');
	is($calls[-1]->{'params'}->{'schedule'}, 'every tuesday', 'the recurrence is the weekday');
	is($calls[-1]->{'params'}->{'text'}, 'take out the garbage', 'the activity is taken from anywhere');
	my @seven = localtime(int($calls[-1]->{'params'}->{'start'} / 1000));
	is($seven[6], 2, 'the first occurrence is a Tuesday');
	is($seven[2], 19, 'at seven in the evening');

	@calls = ();
	my $horizon = answer_life('remind me to do a thing every week for the next 2 months');
	ok($horizon && $horizon->{'handled'}, 'a horizon is understood');
	like($calls[-1]->{'params'}->{'schedule'}, qr/for the next 2 months/, 'the horizon reaches the action');

	@calls = ();
	my $multi = answer_life('remind me to water the plants every Monday and Thursday');
	ok($multi && $multi->{'handled'}, 'several weekdays are understood');
	is($calls[-1]->{'params'}->{'schedule'}, 'every monday and thursday', 'both weekdays reach the action');

	@calls = ();
	my $quiet = answer_life('remind me silently to take out the garbage every Tuesday at 7pm');
	is($calls[-1]->{'params'}->{'silent'}, 1, 'a silent reminder carries its flag');

	ok(!defined answer_life('remind me in twenty minutes'), 'a one-off reminder is left to the Guide');
	ok(!defined answer_life('remind me every sunday'), 'no reminder words is a decline');
}

# ============================================================ 138 sleep this week
{
	@MEASURES_LIVE = @MEASURES;
	matrix('measure/sleep', \&answer_life, [
		[ q{how's my sleep been this week}, 'measure', qr/21\.5 hours this week/ ],
		[ 'how have i been sleeping this week', 'measure', qr/about 7\.17 hours a night over 3 days/ ],
		[ q{what's my sleep trend}, 'measure', qr/21\.5 hours this week/ ],
		[ 'how much sleep did i get this week', 'measure', qr/21\.5 hours this week/ ],
	]);
	@MEASURES_LIVE = grep { $_->{'key'} ne 'sleep' } @MEASURES;
	ok(!defined answer_life(q{how's my sleep been this week}), 'no sleep readings is a decline');
	@MEASURES_LIVE = @MEASURES;
}

# ============================================================ 140 step goal by day
{
	@MEASURES_LIVE = @MEASURES;
	local *subs::budget_calculator = sub {
		return { budgeted => '8000', value => 8400, on_track => 'yes', scope_name => 'day', measure_readings => 2, measures_read => 1, no_data => 0 };
	};
	matrix('measure/goal', \&answer_life, [
		[ 'did i hit my step goal yesterday', 'measure', qr/Yes\. You took 8,400 steps yesterday against a goal of 8,000/ ],
		[ 'did i reach my step goal yesterday', 'measure', qr/hit it/ ],
		[ 'was i on target for steps yesterday', 'measure', qr/yesterday/ ],
		[ 'how did my steps do yesterday', 'measure', qr/steps yesterday/ ],
	]);
	local *subs::budget_calculator = sub {
		return { budgeted => '8000', value => 6200, on_track => 'no', scope_name => 'day', measure_readings => 2, measures_read => 1, no_data => 0 };
	};
	my $miss = answer_life('did i hit my step goal yesterday');
	ok($miss && $miss->{'handled'}, 'a missed goal is answered');
	like($miss->{'speech'}, qr/No\. You took 6,200 steps yesterday/, 'the shortfall is spoken');
	like($miss->{'speech'}, qr/1,800 short/, 'the gap is spoken');
	ok(!defined answer_life('am i on track for my step goal'), 'a goal with no day is left to the measure resolver');

	local *subs::setting_grabber = sub { return '' };
	ok(!defined answer_life('did i hit my step goal yesterday'), 'no step budget is a decline');
}

# ============================================================ 141 last blood pressure
{
	@MEASURES_LIVE = @MEASURES;
	matrix('measure/last', \&answer_life, [
		[ 'when did i last take my blood pressure', 'measure', qr/Your last blood pressure reading was 118\/76 on / ],
		[ 'when was my last blood pressure reading', 'measure', qr/118\/76/ ],
		[ 'how long ago did i check my blood pressure', 'measure', qr/that was 5 days ago/ ],
	]);
	@MEASURES_LIVE = grep { $_->{'key'} ne 'blood_pressure' } @MEASURES;
	ok(!defined answer_life('when did i last take my blood pressure'), 'no blood-pressure reading is a decline');
	@MEASURES_LIVE = @MEASURES;
}

# ============================================================ 142 measure extremes and spans
{
	my $day = 86400000;
	my $now2 = &subs::rightNow();
	@MEASURES_LIVE = (
		{ key => 'weight', value => '180', ts => $now2 - 180 * $day },
		{ key => 'weight', value => '170', ts => $now2 - 2 * $day },
		{ key => 'weight', value => '174', ts => $now2 - $day },
		{ key => 'steps',  value => '1000', ts => $now2 - 8 * 3600000 },
		{ key => 'steps',  value => '3000', ts => $now2 - 2 * 3600000 },
		{ key => 'steps',  value => '4000', ts => $now2 - $day },
	);
	matrix('measure/extremes', \&answer_life, [
		[ q{what is the least i've ever weighed}, 'measure', qr/lowest recorded weight was 170 lb/ ],
		[ 'can you tell me the most i have ever weighed', 'measure', qr/highest recorded weight was 180 lb/ ],
		[ 'how much weight have i gained in the last 6 months', 'measure', qr/lost 6 lb over the last 6 months/ ],
		[ 'how many steps on average do i take a day', 'measure', qr/4,000 steps a day this month/ ],
	]);
	@MEASURES_LIVE = @MEASURES;
}

# ============================================================ 145 grocery budget
{
	local *subs::budget_calculator = sub {
		return { budgeted => 150, value => 92.5, on_track => 'yes', scope_name => 'week', measure_readings => 0, no_data => 0 };
	};
	matrix('budget/remaining', \&answer_life, [
		[ 'how much is left in my grocery budget', 'budget', qr/You have \$?57\.50 left in your grocery budget this week/ ],
		[ 'what\'s left of my grocery budget', 'budget', qr/57\.50/ ],
		[ 'am i over my grocery budget', 'budget', qr/grocery budget/ ],
		[ 'how much grocery budget do i have left', 'budget', qr/57\.50 left/ ],
	]);
	my $r = &subs::life_budget_remaining('grocery');
	ok($r->{'ok'}, 'the remaining reader answers');
	is($r->{'remaining'}, 57.5, 'the remainder is target less spend');
	ok(!defined answer_life('how much is left in my garden budget'), 'an unknown budget declines');

	local *subs::budget_calculator = sub {
		return { budgeted => 150, value => 172.25, on_track => 'no', scope_name => 'week', measure_readings => 0, no_data => 0 };
	};
	my $over = answer_life('how much is left in my grocery budget');
	ok($over && $over->{'handled'}, 'a spent-over budget is answered');
	like($over->{'speech'}, qr/You are \$?22\.25 over your grocery budget this week/, 'the overage is spoken');
}

# ============================================================ 146 rent due
{
	local *Manager::payable_schedules = sub {
		return [
			{ uuid => 'rent1', vendor => 'Rent', item => 'Apartment', next => $now + 9 * 86400000,
			  every => 'monthly', active => 'on', amount => 1200 },
		];
	};
	matrix('budget/rent', \&answer_life, [
		[ 'when is rent due', 'rent_due', qr/Rent is due on .*in 9 days/ ],
		[ 'when does rent come out', 'rent_due', qr/in 9 days/ ],
		[ 'how long until rent is due', 'rent_due', qr/Rent is due/ ],
	]);
	local *Manager::payable_schedules = sub { return [] };
	ok(!defined answer_life('when is rent due'), 'no rent schedule is a decline');
	local *Manager::payable_schedules = sub {
		return [
			{ uuid => 'rent1', vendor => 'Rent', item => 'Apartment', next => $now + 86400000, every => 'monthly', active => 'on' },
			{ uuid => 'rent2', vendor => 'Rent', item => 'Storage',   next => $now + 2 * 86400000, every => 'monthly', active => 'on' },
		];
	};
	ok(!defined answer_life('when is rent due'), 'two rent schedules are ambiguous');
}

# ============================================================ 124 free at three Thursday
{
	@APPTS = (
		{ uuid => 'a1', app => 'programming', type => 'start', timestamp => $thu_2pm, duration => 7200000, notes => 'Team meeting' },
	);
	my $month_end = timelocal(0, 0, 15, 29, 11, 125) * 1000;
	ok(defined &subs::_life_next_weekday_ms(4, 15, 0, $month_end), 'a weekday at month end does not run off the month');
	my $busy = &subs::life_free_busy($thu_2pm + 3600000, $thu_2pm + 7200000);
	ok($busy->{'ok'} && $busy->{'busy'}, 'a 2-4pm event overlaps the three o\'clock hour');
	is($busy->{'count'}, 1, 'one event overlaps');
	my $late = &subs::life_free_busy($thu_2pm + 7200000, $thu_2pm + 10800000);
	ok($late->{'ok'} && !$late->{'busy'}, 'the hour after the event is free');

	@APPTS = (
		{ uuid => 'a2', app => 'programming', type => 'start', timestamp => $thu_330, duration => 900000, notes => 'Standup' },
	);
	my $short = &subs::life_free_busy($thu_2pm + 3600000, $thu_2pm + 7200000);
	ok($short->{'busy'}, 'a 3:30-3:45 event is busy at three');

	@APPTS = (
		{ uuid => 'a1', app => 'programming', type => 'start', timestamp => $thu_2pm, duration => 7200000, notes => 'Team meeting' },
	);
	matrix('freebusy', \&answer_life, [
		[ 'am i free at three on thursday', 'freebusy', qr/not free at 3pm on Thursday; you have Team meeting/ ],
		[ 'do i have anything at three on thursday', 'freebusy', qr/not free at 3pm/ ],
		[ q{is my thursday at three open}, 'freebusy', qr/not free at 3pm/ ],
		[ 'do i have a conflict at three', undef ],
	]);
	@APPTS = ();
	my $free = answer_life('am i free at three on thursday');
	ok($free && $free->{'handled'}, 'an empty calendar answers free');
	like($free->{'speech'}, qr/You are free at 3pm on Thursday/, 'the free hour is spoken');
}

# ============================================================ 127 birthdays
{
	local *subs::resolve_when = sub {
		my ($text) = @_;
		return timelocal(0, 0, 0, 12, 11, 85) * 1000 if ($text // '') =~ /december\s+12/i;
		return timelocal(0, 0, 0, 5, 2, 90) * 1000 if ($text // '') =~ /march\s+5/i;
		return undef;
	};
	local *subs::birthday_directory = sub {
		return { dana_lee => 'December 12 1985', casey_blake => 'March 5 1990' };
	};
	my $r = &subs::life_birthdays(30);
	ok($r->{'ok'}, 'the birthday window answers');
	is($r->{'count'}, 1, 'only the birthday inside thirty days is counted');
	is($r->{'rows'}->[0]->{'name'}, 'Dana Lee', 'the next birthday is named');
	is($r->{'rows'}->[0]->{'days'}, 10, 'the birthday is ten days away');
	my $wide = &subs::life_birthdays(120);
	is($wide->{'count'}, 2, 'a wider window includes the later birthday');

	matrix('birthday', \&answer_life, [
		[ 'whose birthday is coming up', 'birthday', qr/Dana Lee/ ],
		[ 'who has a birthday soon', 'birthday', qr/Dana Lee/ ],
		[ 'any birthdays this month', 'birthday', qr/Dana Lee/ ],
	]);
	local *subs::birthday_directory = sub { return { casey_blake => 'March 5 1990' } };
	ok(!defined answer_life('whose birthday is coming up'), 'no birthday in the window is a decline');
	local *subs::birthday_directory = sub { return {} };
	ok(!defined answer_life('who has a birthday soon'), 'no saved birthdays is a decline');
}

# ============================================================ the wiring
{
	my $acts = read_file('perl/gb/09_voice_actions_house.pl');
	like($acts, qr/app => 'notes', do => 'delete', kind => 'write'/, 'the note delete action is declared');
	like($acts, qr/route => '\/manager\/notes_delete'/, 'the note delete route is named');
	like($acts, qr/app => 'notes', do => 'category', kind => 'read'/, 'the notes-by-category read is declared');
	like($acts, qr/app => 'notes', do => 'categories', kind => 'read'/, 'the category list read is declared');
	like($acts, qr/app => 'clock', do => 'repeat', kind => 'write'/, 'the repeating reminder write is declared');
	like($acts, qr/app => 'measures', do => 'answer', kind => 'read'/, 'the measure read is declared');
	like($acts, qr/app => 'budget', do => 'remaining', kind => 'read'/, 'the budget remainder is declared');
	like($acts, qr/app => 'budget', do => 'rent_due', kind => 'read'/, 'the rent due read is declared');
	like($acts, qr/app => 'clock', do => 'freebusy', kind => 'read'/, 'the free/busy read is declared');
	like($acts, qr/app => 'people', do => 'birthdays', kind => 'read'/, 'the birthday read is declared');

	my $routes = read_file('lib/JawnOS/Routes/manager_misc6.pm')
		. read_file('lib/JawnOS/Routes/manager_misc.pm')
		. read_file('lib/JawnOS/Routes/manager_budget2.pm')
		. read_file('lib/JawnOS/Routes/manager_people2.pm');
	like($routes, qr{/manager/notes/list}, 'the notes list route exists');
	like($routes, qr{/manager/notes/categories}, 'the note categories route exists');
	like($routes, qr{/manager/measures/answer}, 'the measure answer route exists');
	like($routes, qr{/manager/appointment/freebusy}, 'the free/busy route exists');
	like($routes, qr{/manager/appointment/reminder_repeat}, 'the repeating reminder route exists');
	like($routes, qr{/manager/budget/remaining}, 'the budget remaining route exists');
	like($routes, qr{/manager/budget/rent_due}, 'the rent due route exists');
	like($routes, qr{/manager/people/birthdays}, 'the birthday route exists');

	my $people = read_file('perl/help/topics_people.pl');
	like($people, qr/What notes are in errands/, 'the Notes help tells the category question');
	like($people, qr/hit my step goal yesterday/, 'the Measures help tells the named-day goal');
	like($people, qr/whose birthday is coming up/, 'the People help tells the birthday question');
	like($people, qr/when is rent due/, 'the Accounting help tells the rent question');
}

done_testing();
