# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Manager/Part01.pm lib/JawnOS/Manager/Part28.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Resolve.pm lib/JawnOS/Controller/manager_help.pm
# covers:    A Guide create keeps the moment the person named even when the model
#           nests it under params or spells it start/datetime, a future create
#           with no type becomes a start instead of a stop, promote refuses to
#           report "saved" when the writer wrote no row, a prose claim of a
#           save is turned back into a question, a phrase carrying a date is
#           never read as a length, and a correction ("i meant 2027, no 2-27")
#           moves only the part of the date it names.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part01.pm';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	guide_resolve_action guide_when_ms guide_duration_ms guide_correction_ms
	guide_update_changes format_name unformat_name
	rightNow clock_zone_text clock_zone_house clock_zone_adopt device_setter db_insert db_select db_update
	random_string_creator resolve_when
);

# ---------------------------------------------------------------- the aliases
# The model that produced these rows named the moment "start" and the title
# "name"; the browser executor only posts "when"/"title".
{
	my $a = &subs::guide_resolve_action({
		action => 'create', app => '', name => 'Brian Coulbeck',
		start => '2027-01-14T15:00:00-05:00',
	});
	is($a->{'when'}, '2027-01-14T15:00:00', 'create reads the moment from start, dropping the guessed offset');
	is($a->{'title'}, 'Brian Coulbeck', 'create reads the title from name');

	my $b = &subs::guide_resolve_action({
		action => 'remind', app => '', text => 'call Alex',
		at => 'tomorrow at 9am',
	});
	is($b->{'when'}, 'tomorrow at 9am', 'remind reads the moment from at');

	my $c = &subs::guide_resolve_action({
		action => 'update', app => '', date => 'next friday',
	});
	is($c->{'when'}, 'next friday', 'update reads the moment from date');

	my $d = &subs::guide_resolve_action({
		action => 'create', app => '', when => 'in 3 hours', start => '2030-01-01',
	});
	is($d->{'when'}, 'in 3 hours', 'an explicit when is never overwritten by an alias');

	my $e = &subs::guide_resolve_action({ action => 'say', text => 'hi', name => 'ignored' });
	ok(!exists $e->{'title'}, 'the aliases are read only for the write verbs');
}

# ---------------------------------------------------------------- the type
{
	my $now = &subs::rightNow();
	my $future = $now + 30 * 86400 * 1000;
	my $app = 'test_guide_time_' . int(rand(1_000_000));
	# Part28 calls these unqualified (Manager::...), and Part01 is not loaded here.
	# The epoch-millisecond form is a pass-through; anything else is "now".
	local *Manager::guide_when_ms = sub {
		my $v = $_[0];
		return $v + 0 if defined $v && $v =~ /^\s*\d{12,}\s*$/;
		return &subs::rightNow();
	};
	local *Manager::guide_duration_ms = sub { return undef };
	local *subs::clock_zone_text = sub {
		my ($ms, $zone, $format) = @_;
		return '2026-12-10' if defined $format && $format eq '%Y-%m-%d';
		return '12' if defined $format && ($format eq '%H' || $format eq '%M');
		return '12:00pm';
	};

	my $ahead = Manager::guide_stage_appointment(undef, {
		app => $app, timestamp => $future, title => 'ahead', source => 'test',
	});
	is($ahead->{'type'}, 'start', 'a future create with no type is a start');

	my $now_row = Manager::guide_stage_appointment(undef, {
		app => $app, timestamp => $now, title => 'now', source => 'test',
	});
	is($now_row->{'type'}, 'stop', 'a create at now with no type stays a stop');

	my $explicit = Manager::guide_stage_appointment(undef, {
		app => $app, timestamp => $future, title => 'record', type => 'record', source => 'test',
	});
	is($explicit->{'type'}, 'record', 'an explicit type is kept');

	my $blank = Manager::guide_stage_appointment(undef, {
		app => '', timestamp => $future, title => 'no app', source => 'test',
	});
	ok($blank->{'ask'}, 'a blank app asks which app instead of staging a row');

	&subs::db_update('staged_appointments', { status => 'discarded' },
		{ uuid => $_->{'staged'} }) for ($ahead, $now_row, $explicit);
}

# ---------------------------------------------------------------- the promote
# The writer returns an empty hash for a stop that closed nothing. Promote must
# not mark that promoted or answer ok.
{
	my $uuid = 'test-promote-' . int(rand(1_000_000));
	&subs::db_insert('staged_appointments', {
		uuid => $uuid, staged_time => &subs::rightNow(), source => 'test',
		app => 'test_guide_time', type => 'stop', timestamp => &subs::rightNow(),
		title => 'nothing to stop', notes => '', data => '', status => 'pending',
	});

	local *Manager::appointment_writer = sub { return {} };
	my $bad = Manager::guide_promote_staged(undef, $uuid);
	ok($bad->{'error'}, 'a writer that wrote nothing is reported as an error');
	unlike($bad->{'promoted'} // '', qr/\Q$uuid\E/, 'and is not reported as promoted');

	local *Manager::appointment_writer = sub { return { uuid => 'written' }; };
	my $good = Manager::guide_promote_staged(undef, $uuid);
	is($good->{'promoted'}, $uuid, 'a writer that wrote a row is promoted');
	ok(length($good->{'uuid'} // '') && $good->{'uuid'} ne $uuid, 'and names a fresh written row');

	# A create names a start; the writer returns the row it was handed even when
	# the insert never landed. Promote reads the log back before it says ok.
	my $start_uuid = 'test-promote-start-' . int(rand(1_000_000));
	&subs::db_insert('staged_appointments', {
		uuid => $start_uuid, staged_time => &subs::rightNow(), source => 'test',
		app => 'test_guide_time', type => 'start', timestamp => &subs::rightNow() + 86400000,
		title => 'ahead', notes => '', data => '', status => 'pending',
	});
	local *Manager::appointment_writer = sub { return { uuid => 'claimed' }; };
	my $claimed = Manager::guide_promote_staged(undef, $start_uuid);
	ok($claimed->{'error'}, 'a start the writer did not land is not reported saved');
	unlike($claimed->{'promoted'} // '', qr/\Q$start_uuid\E/, 'and is not marked promoted');
	&subs::db_update('staged_appointments', { status => 'discarded' }, { uuid => $start_uuid });

	&subs::db_update('staged_appointments', { status => 'discarded' }, { uuid => $uuid });
}

# ---------------------------------------------------------------- the app
# The model guessed "music" for "start a Brian Coulbeck appointment"; the
# title is the person's whole name, so take their own app.
{
	local *subs::guide_resolve_target = sub {
		my ($text) = @_;
		my $t = lc($text // '');
		if ($t eq 'brian coulbeck' || $t eq 'brian_coulbeck') {
			return { ok => 1, target => { app => 'brian_coulbeck', uuid => 'person-uuid',
				kind => 'person', name => 'Brian Coulbeck' } };
		}
		if ($t eq 'music') {
			return { ok => 1, target => { app => 'music', uuid => 'music-uuid',
				kind => 'app', name => 'Music' } };
		}
		if ($t eq 'appointments' || $t eq 'appointment') {
			return { ok => 1, target => { app => 'appointments', uuid => 'calendar-uuid',
				kind => 'app', name => 'Appointments' } };
		}
		return { ok => 1, target => { app => $t, uuid => 'u', kind => 'app', name => $text } };
	};

	my $a = &subs::guide_resolve_action({
		action => 'create', app => 'music', name => 'Brian Coulbeck',
		start => '2027-01-14T15:00:00-05:00',
	});
	is($a->{'app'}, 'brian_coulbeck', 'an exactly-named person wins over a guessed app');
	like($a->{'app_label'}, qr/Brian Coulbeck/, 'and carries the person label');

	my $b = &subs::guide_resolve_action({
		action => 'create', app => 'music', title => 'evening sit', when => 'in 3 hours',
	});
	is($b->{'app'}, 'music', 'a title that is not a whole person name leaves the app alone');

	my $tx = &subs::guide_resolve_action({
		action => 'create', app => 'appointments', text => 'Brian Coulbeck',
		when => '2027-01-14T15:00',
	});
	is($tx->{'title'}, 'Brian Coulbeck', 'text becomes the title');
	is($tx->{'app'}, 'brian_coulbeck', 'and the container app yields to the person');

	my $claim = &subs::guide_resolve_action({
		action => 'create', app => '', text => 'Appointment with Brian Coulbeck has been scheduled.',
	});
	ok(!length($claim->{'title'} // ''), 'a prose claim is not taken as the title');

	# The model nests the args under params: lift the moment and title out.
	my $p = &subs::guide_resolve_action({
		action => 'create', app => 'appointment',
		params => { name => 'Brian Coulbeck', start => '2027-01-14T15:00:00-05:00' },
	});
	is($p->{'when'}, '2027-01-14T15:00:00', 'a nested params moment is lifted');
	is($p->{'title'}, 'Brian Coulbeck', 'and its name becomes the title');
	is($p->{'app'}, 'brian_coulbeck', 'the container app yields to the named person');

	my $d = &subs::guide_resolve_action({
		action => 'create', app => 'brian_coulbeck', date => '2027-01-14', start => '15:00',
	});
	is($d->{'when'}, '2027-01-14 15:00', 'a date and a clock time are joined');

	my $m = &subs::guide_resolve_action({
		action => 'create', app => 'appointments',
		params => { title => 'Appointment with Brian Coulbeck', datetime => '2027-01-14T15:00:00-05:00' },
	});
	is($m->{'app'}, 'brian_coulbeck', 'a named person inside a container appointment wins');
	is($m->{'when'}, '2027-01-14T15:00:00', 'and the datetime is lifted, with the guessed offset dropped');

	my $t = &subs::guide_resolve_action({
		action => 'create', app => 'appointment', type => 'brian coulbeck',
		date => '2027-01-14T15:00:00-0500',
	});
	is($t->{'title'}, 'brian coulbeck', 'a multi-word type becomes the title');
	ok(!length $t->{'type'}, 'and stops being the type');
	is($t->{'app'}, 'brian_coulbeck', 'a named person in type takes their app');

	my $b = &subs::guide_resolve_action({
		action => 'create', app => 'appointments', body => 'brian coulbeck',
		when => '2027-01-14T15:00',
	});
	is($b->{'title'}, 'brian coulbeck', 'body becomes the title');
	is($b->{'app'}, 'brian_coulbeck', 'and the container app yields to the person');

	my $z = &subs::guide_resolve_action({
		action => 'create', app => 'brian_coulbeck', date => '2027-01-14T15:00:00-03:00',
	});
	is($z->{'when'}, '2027-01-14T15:00:00', 'a guessed offset is dropped so the house clock reads 3pm');

	my $s = &subs::guide_resolve_action({
		action => 'create', app => 'brian_coulbeck', summary => 'Brian Coulbeck appointment',
		when => '2027-01-14T15:00:00',
	});
	is($s->{'title'}, 'Brian Coulbeck appointment', 'summary becomes the title');

	my $sc = &subs::guide_resolve_action({
		action => 'create', app => 'brian_coulbeck', schedule => '2027-01-14T15:00:00-05:00',
	});
	is($sc->{'when'}, '2027-01-14T15:00:00', 'schedule is read as the moment too');

	my $nested = &subs::guide_resolve_action({
		action => 'create', app => 'meeting',
		body => { name => 'Brian Coulbeck', start => '2027-01-14T15:00:00-05:00' },
	});
	is($nested->{'app'}, 'brian_coulbeck', 'a nested body is flattened and the person wins over a vague app');
	is($nested->{'when'}, '2027-01-14T15:00:00', 'and its start is lifted');
}

# ---------------------------------------------------------------- the ISO time
# The model writes starts_at/starts as an ISO 8601 moment. The generic reader
# used to treat the "T" as no boundary and read the seconds as the hour.
{
	my $now = &JawnOSTest::ts(2026, 12, 10, 12, 0, 0);
	my $ms = &subs::resolve_when('2027-01-14T15:00:00-05:00', $now);
	is(&JawnOSTest::ymd($ms), '2027-01-14', 'an ISO moment keeps its date');
	my @g = gmtime($ms / 1000);
	is($g[2], 20, 'and a -05:00 offset lands 15:00 at 20:00 UTC');
	my $local = &subs::resolve_when('2027-01-14T15:00:00', $now);
	my @l = localtime($local / 1000);
	is($l[2], 15, 'an offset-less ISO moment keeps the house clock hour');
	is(&JawnOSTest::ymd($local), '2027-01-14', 'and its year, not 1900 years later');
}

# ---------------------------------------------------------------- the claim
{
	my $help = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
	like($help, qr/I have not saved that yet\. Should I\?/,
		'a prose claim of a saved appointment is turned into a question');
}

# ---------------------------------------------------------------- the date fragment
# "start brian coulbeck jan 14 2-27 3pm" was filed as a 27-minute appointment:
# the length reader summed every number it met. A phrase that names a date or a
# clock time is not a length, a bare year is not a length, and "2-27" is
# February 27 rather than "now" or a subtraction.
{
	is(&Manager::guide_duration_ms('2-27', 'usual'), undef,
		'a month-day pair is not a length');
	is(&Manager::guide_duration_ms('jan 14 2-27 3pm', 'usual'), undef,
		'a phrase carrying a date and a clock time is not a length');
	is(&Manager::guide_duration_ms('2027', 'usual'), undef,
		'a bare year is not a length');
	is(&Manager::guide_duration_ms('27', 'usual'), 1620000,
		'a single bare number is still minutes');
	is(&Manager::guide_duration_ms('1 hour 30 minutes', 'usual'), 5400000,
		'a spelled-out length still reads');
	is(&Manager::guide_duration_ms('5m', 'usual'), 300000,
		'a compact length still reads');

	my $now = &JawnOSTest::ts(2026, 12, 10, 12, 0, 0);
	local *subs::rightNow = sub { return $now };
	my $feb = &Manager::guide_when_ms('2-27');
	is(&JawnOSTest::ymd($feb), '2026-02-27',
		'a month-day pair reads as that date in the current year');
	my @f = localtime($feb / 1000);
	is($f[2], 12, 'and keeps the time of day it was said at');
	my $slash = &Manager::guide_when_ms('2/27');
	is(&JawnOSTest::ymd($slash), '2026-02-27', 'the slash form reads the same way');
}

# ---------------------------------------------------------------- the correction
# "i meant 2027, no 2-27" moves only the part it names: the year, or the month
# and day, keeping the appointment's own clock time. Read in the house zone, the
# way the person reads the row.
{
	my $target = {
		app => 'brian_coulbeck', type => 'start',
		timestamp => &Manager::guide_when_ms('2026-01-14 15:00'),
	};
	my $year = &Manager::guide_update_changes($target, { when => '2027' });
	is(&JawnOSTest::ymd($year->{'timestamp'}), '2027-01-14',
		'a bare year moves the year and keeps the month and day');
	my @y = localtime($year->{'timestamp'} / 1000);
	is(0 + &subs::clock_zone_text($year->{'timestamp'}, &subs::clock_zone_house(), '%H'), 15,
		'and keeps the clock time the appointment had (read in the house zone)');

	my $md = &Manager::guide_update_changes($target, { when => '2-27' });
	is(&JawnOSTest::ymd($md->{'timestamp'}), '2026-02-27',
		'a month-day correction moves the day and keeps the year');
	my @m = localtime($md->{'timestamp'} / 1000);
	is(0 + &subs::clock_zone_text($md->{'timestamp'}, &subs::clock_zone_house(), '%H'), 15,
		'and its clock time (read in the house zone)');

	my $full = &Manager::guide_update_changes($target, { when => '2027-03-04 09:30' });
	my @g = localtime($full->{'timestamp'} / 1000);
	is(&JawnOSTest::ymd($full->{'timestamp'}), '2027-03-04', 'a full moment still moves everything');
	is(0 + &subs::clock_zone_text($full->{'timestamp'}, &subs::clock_zone_house(), '%H'), 9,
		'including the hour (read in the house zone)');
	is($g[1], 30, 'and the minute');

	ok(!defined &Manager::guide_correction_ms('sometime soon', $target),
		'a phrase that anchors no part of the date is left to the resolver');
}

done_testing();
