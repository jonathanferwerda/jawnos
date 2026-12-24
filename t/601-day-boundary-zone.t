# tests-for: lib/JawnOS/Domain/Device2.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Recall.pm lib/JawnOS/Domain/LifeVoice.pm lib/JawnOS/Manager/Part28.pm lib/JawnOS/Manager/Part01.pm
# covers:    "Today" is the person's calendar, not the box's. The house keeps its
#            operating-system clock on UTC on purpose, so period_bounds used to
#            start the day at midnight UTC; the Guide's prompt even told the model
#            the UTC hour. The shared bound helper now adopts the configured house
#            zone (clock_zone_house, Eastern by default), the Guide's prompt and
#            its written-date parser use it, and recall's yesterday/last week are
#            the period before today's own start rather than "now minus 24h".

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

# JawnOSTest pins the process to UTC, which is the case this fixes.

# --- a normal Eastern day ----------------------------------------------------
{
	no warnings 'redefine';
	local *subs::clock_zone_house = sub { 'America/New_York' };
	my $now = ts(2026, 12, 4, 3, 30);   # 22:30 EST on Dec 3
	my ($begin, $end) = subs::period_bounds('day', $now);
	is($begin, ts(2026, 12, 3, 5, 0), 'midnight Eastern is 05:00Z');
	is($end, ts(2026, 12, 4, 5, 0), 'the next midnight is 05:00Z');
	is($end - $begin, 24 * 3600 * 1000, 'a normal Eastern day is 24 hours');
}

# --- the zone is the setting, not a hardcoded Eastern ----------------------
{
	no warnings 'redefine';
	local *subs::clock_zone_house = sub { 'Asia/Tokyo' };
	my $now = ts(2026, 12, 3, 16, 0);   # 01:00 JST on Dec 4
	my ($begin, $end) = subs::period_bounds('day', $now);
	is($begin, ts(2026, 12, 3, 15, 0), 'midnight JST is 15:00Z');
	is($end, ts(2026, 12, 4, 15, 0), 'the next JST midnight is 15:00Z');
}

# --- the spring-forward day is 23 hours ------------------------------------
{
	no warnings 'redefine';
	local *subs::clock_zone_house = sub { 'America/New_York' };
	my $now = ts(2026, 3, 8, 12, 0);    # 07:00 EST, before the 2am change
	my ($begin, $end) = subs::period_bounds('day', $now);
	is($begin, ts(2026, 3, 8, 5, 0), 'the DST day starts at 05:00Z');
	is($end, ts(2026, 3, 9, 4, 0), 'and ends at 04:00Z');
	is($end - $begin, 23 * 3600 * 1000, 'spring-forward makes a 23-hour day');
}

# --- a week still begins on Sunday, on the person's clock ------------------
{
	no warnings 'redefine';
	local *subs::clock_zone_house = sub { 'America/New_York' };
	my ($begin) = subs::period_bounds('week', ts(2026, 12, 4, 3, 30));  # Thu 22:30 EST
	is($begin, ts(2026, 11, 29, 5, 0), 'the week begins Sunday midnight Eastern');
}

# --- yesterday is today's start minus an instant, not now minus 24h -------
{
	no warnings 'redefine';
	local *subs::clock_zone_house = sub { 'America/New_York' };
	my ($begin, $end) = subs::_recall_period_bounds('yesterday', ts(2026, 3, 9, 4, 30));  # 00:30 EDT
	is($begin, ts(2026, 3, 8, 5, 0), 'yesterday begins at Mar 8 midnight Eastern');
	is($end, ts(2026, 3, 9, 4, 0), 'and ends at Mar 9 midnight Eastern');
}

# --- a written date is read on the house clock -----------------------------
{
	no warnings 'redefine';
	local *subs::clock_zone_house = sub { 'America/New_York' };
	is(subs::guide_resolve_when('2026-12-03 15:00'), ts(2026, 12, 3, 20, 0),
		'a written 3pm is Eastern, not UTC');
}

# --- the prompt and the callers say what they mean -------------------------
my $help = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
like($help, qr/clock_zone_text\(&subs::rightNow\(\), \$house_zone/,
	'the Guide prompt formats the house clock');
like($help, qr/A day starts at midnight in that zone/,
	'and tells the model where the day starts');
like($help, qr/Stored timestamps are epoch milliseconds/,
	'and states the epoch-ms storage convention');

my $recall = read_file(root() . '/lib/JawnOS/Domain/Recall.pm');
like($recall, qr/clock_zone_adopt\(&subs::clock_zone_house\(\)\)/,
	'recall adopts the house zone for the whole answer');
unlike($recall, qr/period_bounds\('day', \$now - 86400000\)/,
	'yesterday is no longer "now minus 24 hours"');

my $device2 = read_file(root() . '/lib/JawnOS/Domain/Device2.pm');
like($device2, qr/clock_zone_adopt\(&subs::clock_zone_house\(\)\)/,
	'the shared period_bounds adopts the house zone');

my $life = read_file(root() . '/lib/JawnOS/Domain/LifeVoice.pm');
like($life, qr/clock_zone_adopt\(&subs::clock_zone_house\(\)\)/,
	'the life day-start adopts the house zone');

my $guide = read_file(root() . '/lib/JawnOS/Domain/Guide.pm');
like($guide, qr/clock_zone_adopt\(&subs::clock_zone_house\(\)\)/,
	'guide_resolve_when parses written dates in the house zone');

my $part28 = read_file(root() . '/lib/JawnOS/Manager/Part28.pm');
like($part28, qr/clock_zone_adopt\(&subs::clock_zone_house\(\)\)/,
	'help_where parses a written moment in the house zone');

my $part01 = read_file(root() . '/lib/JawnOS/Manager/Part01.pm');
like($part01, qr/clock_zone_adopt\(&subs::clock_zone_house\(\)\)/,
	'the time machine reads a written date in the house zone, so a late-evening phrase keeps its day');

# --- a span is not a calendar period ---------------------------------------
{
	no warnings 'redefine';
	local *subs::clock_zone_house = sub { 'UTC' };
	my $now = ts(2026, 12, 4, 12, 0);
	my ($from, $to, $label, $unit, $count) = subs::period_span('6 months', $now);
	is($unit, 'month', 'a span keeps its unit');
	is($count, 6, 'and its count');
	is($to, $now, 'and ends now');
	is($from, $now - 180 * 86400 * 1000, 'six 30-day months back');
	like($label, qr/over the last 6 months/, 'the label reads in a sentence');
	my (undef, undef, $month_label) = subs::period_span('month', $now);
	is($month_label, 'this month', 'a calendar month keeps its own label');
}

done_testing();
