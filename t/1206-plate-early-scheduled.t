# tests-for: lib/JawnOS/Domain/Calendar.pm lib/JawnOS/Domain/Appointment.pm lib/JawnOS/Manager/Part05.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Plates.pm
# covers:    a home plate that arrives early starts the scheduled row through the
#            delay movement instead of writing a twin; the selection takes only
#            the nearest unseen plan ahead, the re-anchor keeps the uuid, length
#            and child offsets, and the writer relays no new row for a re-anchor
#            and refuses a plan that has already begun

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use Mojo::JSON qw(encode_json);

my $root = JawnOSTest::root();
my $app  = 'plateplan';
my $now  = &subs::rightNow();

# The isolated copy is otherwise a snapshot of the house. Clear every other
# duties row and this app's appointments so no real plate or plan can interfere.
my $duties = &subs::db_query("select uuid from settings where setting='home_plate_duties'")->hashes;
&subs::db_delete('settings', { uuid => $_->{'uuid'} }) for @{$duties};
&subs::db_query('delete from appointments where app=? or app=?', $app, 'plateplanchild');

my $plan_uuid = 'plateplan-scheduled';
my $plan_at   = $now + 5 * 60 * 1000;
my $plan_len  = 30 * 60 * 1000;
&subs::db_insert('appointments', {
	app => $app, uuid => $plan_uuid, type => 'start',
	timestamp => $plan_at, stop_timestamp => $plan_at + $plan_len,
	duration => '-' . $plan_len, server_time => $now, seen => undef,
});

# --- the selection ----------------------------------------------------------
my $found = &subs::scheduled_start_row($app, $now);
ok($found && $found->{'uuid'} eq $plan_uuid, 'the nearest planned start ahead is found');
ok(!defined &subs::scheduled_start_row($app, $now, 60 * 1000), 'a plan beyond the horizon is not adopted');

&subs::db_update('appointments', { seen => 'yes' }, { uuid => $plan_uuid });
ok(!defined &subs::scheduled_start_row($app, $now), 'an announced plan is left alone');
&subs::db_update('appointments', { seen => undef }, { uuid => $plan_uuid });

&subs::db_update('appointments', { stop_seen => 'yes' }, { uuid => $plan_uuid });
ok(!defined &subs::scheduled_start_row($app, $now), 'a plan already begun is left alone');
&subs::db_update('appointments', { stop_seen => undef }, { uuid => $plan_uuid });

# --- the re-anchor ----------------------------------------------------------
my $child_uuid = 'plateplan-child';
&subs::db_insert('appointments', {
	app => 'plateplanchild', uuid => $child_uuid, type => 'start',
	timestamp => $plan_at + 10 * 60 * 1000,
	stop_timestamp => $plan_at + 20 * 60 * 1000,
	duration => '-' . (10 * 60 * 1000), server_time => $now,
	source_uuid => $plan_uuid,
});
my $grandchild_uuid = 'plateplan-grandchild';
&subs::db_insert('appointments', {
	app => 'plateplaingrandchild', uuid => $grandchild_uuid, type => 'start',
	timestamp => $plan_at + 12 * 60 * 1000,
	stop_timestamp => $plan_at + 15 * 60 * 1000,
	duration => '-' . (3 * 60 * 1000), server_time => $now,
	source_uuid => $child_uuid,
});

my $early   = $now + 2 * 60 * 1000;
my $started = &subs::scheduled_start_early($found, $early, $now, { subtype => 'navigation' });
is($started->{'uuid'}, $plan_uuid, 'the plan keeps its uuid');
is($started->{'timestamp'}, $early, 'its start moves to the arrival');
is($started->{'stop_timestamp'}, $early + $plan_len, 'its length is kept, so its stop moves with it');
is($started->{'subtype'}, 'navigation', 'the plate names the session it started');
is($started->{'seen'}, 'yes', 'the start is not left for the Alarm to announce again');
is(scalar @{ &subs::db_query('select uuid from appointments where app=?', $app)->hashes }, 1,
	'and no twin is written');

my $child = &subs::db_select('appointments', undef, { uuid => $child_uuid })->hash;
is($child->{'timestamp'}, $early + 10 * 60 * 1000,
	'a child default keeps its own delay from the moved parent');
is($child->{'stop_timestamp'}, $early + 20 * 60 * 1000,
	'and its own window moves with it too');
my $grandchild = &subs::db_select('appointments', undef, { uuid => $grandchild_uuid })->hash;
is($grandchild->{'timestamp'}, $early + 12 * 60 * 1000,
	'a default child of a default child moves with the same offset');
is($grandchild->{'stop_timestamp'}, $early + 15 * 60 * 1000,
	'and its own window too');

# --- the plate hands the planned uuid to the writer -------------------------
# Reset the plan to a future row for the navigation pass.
&subs::db_update('appointments', {
	type => 'start', timestamp => $plan_at, stop_timestamp => $plan_at + $plan_len,
	duration => '-' . $plan_len, seen => undef, stop_seen => undef, subtype => undef,
}, { uuid => $plan_uuid });
&subs::db_delete('appointments', { uuid => $child_uuid });
&subs::db_delete('appointments', { uuid => $grandchild_uuid });

my $duty = {
	uuid => 'plateplan-duty', placement => 'within', action => 'start',
	areas => [ { shape => 'circle', lat => 43.0, lon => -81.0, radius_m => 25 } ],
};
&subs::setting_setter({ app => $app, setting => 'home_plate_duties', value => encode_json([ $duty ]) });
&subs::setting_setter({ app => $app, setting => 'toggle', value => 'off' });
&subs::setting_setter({ app => $app, setting => 'site_type', value => 'public' });

my @writes;
{
	no warnings 'redefine';
	local *Manager::appointment_writer = sub { push @writes, [ @_ ]; return 1 };
	local *subs::navigation_information = sub { return {} };
	&subs::navigation_automation({
		signatorial => 'plateplan-sign',
		latitude => 43.0, longitude => -81.0, accuracy => '5', timestamp => $now,
	}, 'gps');
}
is(scalar @writes, 1, 'an inside fix on the plate acts once');
is($writes[0]->[1]->{'scheduled_uuid'}, $plan_uuid,
	'and names the planned row for the writer to adopt');
ok($writes[0]->[1]->{'uuid'} && $writes[0]->[1]->{'uuid'} ne $plan_uuid,
	'and leaves the plan uuid to the writer\'s re-anchor');
is($writes[0]->[1]->{'type'}, 'start', 'and the duty action is a start');

# --- the writer re-anchors instead of inserting -----------------------------
require "$root/lib/JawnOS/Manager/Part05.pm";

{ package PlatePlanCtx;
  sub new { bless {}, shift }
  sub param { return undef }
  sub req { return bless {}, 'PlatePlanReq' }
}
{ package PlatePlanRows;
  sub new { my ($class, @rows) = @_; return bless { rows => \@rows }, $class }
  sub hash { return $_[0]->{'rows'}[0] }
  sub hashes { return $_[0]->{'rows'} }
}

my ($relayed, $inserted, $called, $maker, $clocked, $automated, $themed, $settled) = (0, [], undef, 0, 0, 0, 0, 0);
my $live_plan = {
	app => $app, uuid => $plan_uuid, type => 'start',
	timestamp => $plan_at, stop_timestamp => $plan_at + $plan_len,
	duration => '-' . $plan_len, server_time => $now, seen => undef,
};

{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::rightNow = sub { return $now };
	local *subs::signatorial_designer = sub { return 'plateplan-sign' };
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	local *subs::setting_initializer = sub { return { app => $_[0], duration => 0 } };
	local *subs::typesetter = sub { return ($_[0], undef) };
	local *subs::settings_grabber = sub { return {} };
	local *subs::setting_grabber = sub { return {} };
	local *subs::unformat_name = sub { return $_[0] };
	local *Manager::record_source_param = sub { return undef };
	local *subs::ago_calc = sub { return 1 };
	local *Manager::warranty_resolve = sub { return 1 };
	local *subs::db_select = sub {
		my ($table, $fields, $where) = @_;
		return PlatePlanRows->new($live_plan)
			if $where && defined $where->{'uuid'} && $where->{'uuid'} eq $plan_uuid;
		return PlatePlanRows->new();
	};
	local *subs::scheduled_start_early = sub {
		$called = [ @_ ];
		return { %{$_[0]}, timestamp => $_[1], uuid => $_[0]->{'uuid'}, type => 'start' };
	};
	local *subs::db_insert = sub { push @$inserted, { %{$_[1]} }; return 1 };
	local *subs::db_update = sub { return 1 };
	local *subs::appt_header_printer = sub { return ('header', []) };
	local *subs::source_header_printer = sub { return 1 };
	local *subs::usual_appointment_maker = sub { $maker++; return ({}, {}, undef, undef) };
	local *subs::cache_delete = sub { return 1 };
	local *subs::subprocessor = sub { my ($body) = @_; eval { $body->() }; return 1 };
	local *subs::remote_relay_request = sub { $relayed++; return 1 };
	local *subs::intelligent_automation_toggle = sub { $automated++ if ($_[0]->{'state'} // '') eq 'on'; return 1 };
	local *subs::appointment_theme_push = sub { $themed++; return 1 };
	local *subs::silence_appointment_settle = sub { $settled++; return 1 };
	local *subs::visibility_cache_clear = sub { return 1 };
	local *subs::lockdown_sweep = sub { return 1 };
	local *subs::clock_appointment_sync = sub { $clocked++; return 1 };
	local *subs::evaluation_run_trigger = sub { return 1 };
	local *Manager::budget_runner = sub { return 1 };
	local *Manager::warehouse_money_mirror = sub { return 1 };
	local *Websocket::send = sub { return 1 };
	local *Websocket::console_command = sub { return [ @_ ] };

	my $written = Manager::appointment_writer(PlatePlanCtx->new, {
		app => $app, type => 'start', timestamp => $now, server_time => $now,
		uuid => 'fresh-twin', scheduled_uuid => $plan_uuid, subtype => 'navigation',
		seen => 'yes', warranty => '-1h',
	});
	is(scalar @{$inserted}, 0, 'the writer does not insert a twin');
	ok($called && $called->[0]->{'uuid'} eq $plan_uuid, 'it hands the plan to the re-anchor');
	is($written->{'uuid'}, $plan_uuid, 'and answers with the plan row');
	is($relayed, 0, 'a re-anchor is not relayed as a new row');
	is($maker, 1, 'a plan written without model/options asks the maker when it starts');
	is($clocked, 1, 'the Clock alarm is moved to the next start ahead');
	is($automated, 1, 'and the start still drives the hardware on');
	is($themed, 1, 'and changes the desk theme');
	is($settled, 1, 'and settles the house silence');

	# A plan that has already begun is not adopted; the visit is its own row.
	$live_plan->{'stop_seen'} = 'yes';
	@{$inserted} = ();
	$called = undef;
	$relayed = 0;
	$clocked = 0;
	$written = Manager::appointment_writer(PlatePlanCtx->new, {
		app => $app, type => 'start', timestamp => $now, server_time => $now,
		uuid => 'fresh-twin', scheduled_uuid => $plan_uuid, subtype => 'navigation',
		seen => 'yes', warranty => '-1h',
	});
	ok(!$called, 'a plan already begun is not re-anchored');
	is(scalar @{$inserted}, 1, 'and the visit is written as its own row');
	is($inserted->[0]->{'uuid'}, 'fresh-twin', 'with its own uuid');
	is($relayed, 1, 'and it goes to the relay like any new row');
}

done_testing();
