# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part01.pm
# covers:    A spoken history/visit question is answered from the person's own
#           appointments without a model. guide_resolve_target names the
#           record's app, the answer reads only that app's rows, and reports the
#           past-only last, the next, the first, a stop's duration and a count.
#           An ambiguous name asks which one was meant, an entity it cannot
#           resolve is left to the Guide, a bare "next appointment" is not
#           claimed, and the weather fast path still owns a weather question.
#           help_search itself (the typed Guide's find) also reports a
#           past-only last, never a future row.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojo::SQLite;
use Time::Piece;
use Time::Local qw(timelocal);

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

require 'JawnOS/Domain/VoiceFunnel.pm';

# A throwaway database holds only the appointments this resolver reads.
my $dbfile = "$JawnOSTest::SANDBOX/history-visit-unit.sqlite";
unlink $dbfile if -e $dbfile;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table appointments (uuid text, app text, type text, timestamp text, duration integer, notes text, file text, project text, club text, account text, vendor text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table people (uuid text, name text, privilege text, status text, created text, ost text, server_time text, app text, roles text, pin_hash text, pin_salt text, pin_set_at text, till_token_hash text, till_token_at text)');
$db->query('create table roles (uuid text, name text, department text, permissions text, builtin integer, server_time text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');

my $now = &subs::rightNow();
my $day = 86400000;
my %ts = (
	first => $now - 30 * $day,
	last  => $now - 2 * $day,
	next  => $now + 3 * $day,
);

my $i = 0;
my $insert = sub {
	my ($app, $type, $timestamp, $duration, $notes) = @_;
	$db->query('insert into appointments (uuid, app, type, timestamp, duration, notes) values (?, ?, ?, ?, ?, ?)',
		'u' . ++$i, $app, $type, $timestamp, $duration, $notes);
};

# Person rows: an old start, a recent start, and a future appointment. The
# future one must never be spoken as "last".
$insert->('alex_morgan', 'start', $ts{'first'}, undef, 'saw Alex Morgan');
$insert->('alex_morgan', 'start', $ts{'last'},  undef, 'saw Alex Morgan');
$insert->('alex_morgan', 'start', $ts{'next'},  undef, 'Alex Morgan appointment');

# Place rows: two completed stops; the recent stop is -1076406 ms (17m 56s).
$insert->('river_trail', 'stop', $now - 9 * $day, -1200000, 'River Trail');
$insert->('river_trail', 'stop', $now - 7 * $day, -1076406, 'River Trail');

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

# The named constructs the Guide resolves: Alex is a person, River Trail a place,
# and Someone is two distinct people with the same display name (the ambiguity
# case). guide_resolve_target reads these settings/people rows, never the
# appointment notes.
my $device = &subs::device_setter();
my $set_n = 0;
sub setting_row {
	my ($app, $setting, $value) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$setting, $value, $app, $device, 'set-' . $set_n, $now);
}
sub person_row {
	my ($app, $name, $uuid) = @_;
	$db->query('insert into people (uuid, name, privilege, status, created, app, roles, server_time) values (?,?,?,?,?,?,?,?)',
		$uuid, $name, 'resident', 'active', $now, $app, '[]', $now);
}
foreach my $app (qw(alex_morgan someone_one someone_two)) {
	setting_row($app, 'pos', 'person');
	setting_row($app, 'uuid', 'uuid-' . $app);
}
setting_row('river_trail', 'pos', 'place');
setting_row('river_trail', 'uuid', 'uuid-river_trail');
person_row('alex_morgan', 'Alex Morgan', 'p-alex');
person_row('someone_one', 'Someone', 'p-someone-one');
person_row('someone_two', 'Someone', 'p-someone-two');

# The history answer uses the same date shape as help_search; mirror it here.
my $when = sub {
	my ($ms) = @_;
	my $s = localtime($ms / 1000)->strftime('%A %B %d, %Y at %I:%M%p');
	$s =~ s/\b0(\d):/$1:/;
	$s =~ s/(\d)([AP]M)\b/$1 $2/;
	return $s;
};

&subs::preload('appointment_private_now');

{
	# guide_resolve_target names the app from the fixture's settings/people rows;
	# these stubs keep visibility and privacy out of the unit's way.
	local *subs::rightNow = sub { return $now };
	local *Manager::help_app_visible = sub { return 1 };
	local *subs::appointment_private_now = sub { return 0 };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };

	# ------------------------------------------------------------ last
	my $last = &subs::voice_funnel_history_answer('when did i last see alex morgan', { chip_id => 'x' });
	ok($last && $last->{'handled'}, 'a last-seen question is handled');
	is($last->{'kind'}, 'history', 'the answer is a history answer');
	is($last->{'app'}, 'alex_morgan', 'the app is the person');
	is($last->{'which'}, 'last', 'the question is a last');
	like($last->{'speech'}, qr/^You last saw Alex Morgan on /, 'the speech names the person');
	like($last->{'speech'}, qr/\Q@{[ $when->($ts{'last'}) ]}\E/, 'last is the most recent past row');
	unlike($last->{'speech'}, qr/\Q@{[ $when->($ts{'next'}) ]}\E/, 'a future row is never last');
	unlike($last->{'speech'}, qr/\d::\d/, 'the spoken date never doubles the colon in a clock time');
	like(&subs::_voice_funnel_when(timelocal(0, 48, 13, 7, 10, 126) * 1000),
		qr/ at 1:48 PM\z/, 'a single-digit hour keeps one colon and a space before PM');

	# ------------------------------------------------------------ next
	my $next = &subs::voice_funnel_history_answer('when is the next time i see alex morgan', { chip_id => 'x' });
	ok($next, 'a next-seen question is handled');
	is($next->{'which'}, 'next', 'the question is a next');
	like($next->{'speech'}, qr/^You next see Alex Morgan on /, 'the speech names the next meeting');
	like($next->{'speech'}, qr/\Q@{[ $when->($ts{'next'}) ]}\E/, 'next is the first future row');
	unlike($next->{'speech'}, qr/\Q@{[ $when->($ts{'last'}) ]}\E/, 'next is not a past row');

	# ------------------------------------------------------------ first
	my $first = &subs::voice_funnel_history_answer('when did i first see alex morgan', { chip_id => 'x' });
	ok($first, 'a first-seen question is handled');
	is($first->{'which'}, 'first', 'the question is a first');
	like($first->{'speech'}, qr/^You first saw Alex Morgan on /, 'the speech says first');
	like($first->{'speech'}, qr/\Q@{[ $when->($ts{'first'}) ]}\E/, 'first is the oldest row');

	# ------------------------------------------------------------ duration
	my $duration = &subs::voice_funnel_history_answer('how long was my last visit to river trail', { chip_id => 'x' });
	ok($duration, 'a visit duration question is handled');
	is($duration->{'which'}, 'duration', 'the question is a duration');
	like($duration->{'speech'}, qr/^Your last visit to River Trail lasted /, 'the speech names the visit');
	like($duration->{'speech'}, qr/17 minutes 56 seconds/, 'the stop duration is read from its ms accrual');
	like($duration->{'speech'}, qr/\Q@{[ $when->($now - 7 * $day) ]}\E/, 'the duration names the stop date');

	# ------------------------------------------------------------ last at a place
	my $at = &subs::voice_funnel_history_answer('when was i last at river trail', { chip_id => 'x' });
	ok($at, 'a last-at-place question is handled');
	is($at->{'which'}, 'last', 'the question is a last');
	like($at->{'speech'}, qr/^You were last at River Trail on /, 'the speech uses the place form');
	like($at->{'speech'}, qr/for 17 minutes 56 seconds/, 'the last place stop carries its duration');

	# A future start at a place is still its next visit.
	$insert->('river_trail', 'start', $now + 5 * $day, undef, 'River Trail');
	my $next_visit = &subs::voice_funnel_history_answer('when is the next time i visit river trail', { chip_id => 'x' });
	ok($next_visit, 'a next-visit question is handled');
	is($next_visit->{'which'}, 'next', 'the question is a next');
	like($next_visit->{'speech'}, qr/^Your next visit to River Trail is on /,
		'a future start is the next visit');

	# ------------------------------------------------------------ count
	my $count = &subs::voice_funnel_history_answer('how many times have i been to river trail', { chip_id => 'x' });
	ok($count, 'a count question is handled');
	is($count->{'which'}, 'count', 'the question is a count');
	like($count->{'speech'}, qr/^You have been to River Trail 2 times\.$/, 'the stop rows are counted');

	# ------------------------------------------------------------ open start
	$insert->('river_trail', 'start', $now - 10 * 60 * 1000, undef, 'River Trail');
	my $open = &subs::voice_funnel_history_answer('how long did i stay at river trail', { chip_id => 'x' });
	ok($open, 'an open visit is still handled');
	like($open->{'speech'}, qr/still open/, 'an open start reports no invented length');
	unlike($open->{'speech'}, qr/minutes|seconds/, 'an open start invents no duration');

	my $open_at = &subs::voice_funnel_history_answer('when was i last at river trail', { chip_id => 'x' });
	ok($open_at, 'a last-at question with a recent open start is handled');
	like($open_at->{'speech'}, qr/^You are at River Trail now, since /,
		'a recent open start reads as where the person is now');

	my $mail = &subs::voice_funnel_history_answer('when did i last message alex morgan', { chip_id => 'x' });
	ok(!defined $mail, 'a mail question is left to the Guide, not read from appointments');

	# ------------------------------------------------------------ unresolvable
	my $unknown = &subs::voice_funnel_history_answer('when did i last see nobody nowhere', { chip_id => 'x' });
	ok(!defined $unknown, 'an unresolvable entity is left to the model');

	my $bare = &subs::voice_funnel_history_answer('when is the next appointment', { chip_id => 'x' });
	ok(!defined $bare, 'a bare next appointment is left to the Guide');

	{
		my $tie = &subs::voice_funnel_history_answer('when did i last see someone', { chip_id => 'x' });
		ok($tie && $tie->{'handled'}, 'two same-named people are handled with a question');
		is($tie->{'kind'} // '', 'history', 'as a history answer');
		ok(!defined $tie->{'app'}, 'no app is silently picked for an ambiguous name');
		like($tie->{'speech'} // '', qr/Which one did you mean/, 'asking which person was meant');
		is_deeply(
			[ sort map { $_->{'app'} // '' } @{ $tie->{'candidates'} || [] } ],
			[ 'someone_one', 'someone_two' ],
			'both same-named candidates are offered',
		);
	}

	# ------------------------------------------------------------ fast path
	my $fast = &subs::voice_funnel_fast('when did i last see alex morgan', { chip_id => 'x' });
	ok($fast && $fast->{'handled'}, 'the fast path claims a history question');
	is($fast->{'kind'}, 'history', 'the fast path reports a history answer');

	local *subs::signatorial_designer = sub { return 'test-device' };
	local *subs::weather_device_fix = sub { return { lat => 42.97, lon => -82.40 } };
	local *subs::weather_fetch = sub {
		return {
			current => { temperature => 4, condition => 'Cloudy' },
			daily => [], hourly => [],
		};
	};
	my $weather = &subs::voice_funnel_fast("what's the weather", { chip_id => 'x' });
	ok($weather && $weather->{'kind'} eq 'weather', 'a weather question still takes the weather path');
}

{
	# help_search backs the typed Guide's find. Its last is the newest moment at
	# or before now, so a future appointment is next, never last.
	require 'JawnOS/Manager/Part01.pm';
	local *Manager::help_app_visible = sub { return 1 };
	local *subs::appointment_private_now = sub { return 0 };
	local *subs::private_reachable_now = sub { return 0 };

	my $found = &Manager::help_search('alex morgan');
	is($found->{'last'}->{'ts'}, $ts{'last'}, 'find last is the newest past row');
	is($found->{'next'}->{'ts'}, $ts{'next'}, 'find next is the earliest future row');
	is($found->{'first'}->{'ts'}, $ts{'first'}, 'find first is still the oldest row');

	# An app with only past rows still reports its own last.
	$insert->('archived_app', 'start', $now - 20 * $day, undef, 'archived one');
	$insert->('archived_app', 'start', $now - 4 * $day, undef, 'archived two');
	my $past = &Manager::help_search('archived_app');
	is($past->{'last'}->{'ts'}, $now - 4 * $day, 'an all-past app reports its newest past row as last');
	ok(!defined $past->{'next'}, 'an all-past app has no next');
}

done_testing();
