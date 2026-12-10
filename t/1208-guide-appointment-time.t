# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Manager/Part28.pm
# covers:    A Guide create keeps the moment the person named even when the model
#           spells it "start" (or "name" for the title), a future create with no
#           type becomes a start instead of a stop, and promote refuses to report
#           "saved" when the writer wrote no row.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part28.pm';

subs::preload($_) for qw(
	guide_resolve_action guide_when_ms guide_duration_ms format_name unformat_name
	rightNow clock_zone_text device_setter db_insert db_select db_update
	random_string_creator
);

# ---------------------------------------------------------------- the aliases
# The model that produced these rows named the moment "start" and the title
# "name"; the browser executor only posts "when"/"title".
{
	my $a = &subs::guide_resolve_action({
		action => 'create', app => '', name => 'Brian Coulbeck',
		start => '2027-01-14T15:00:00-05:00',
	});
	is($a->{'when'}, '2027-01-14T15:00:00-05:00', 'create reads the moment from start');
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
}

done_testing();
