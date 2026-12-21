# tests-for: lib/JawnOS/Manager/Part28.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Part05.pm lib/JawnOS/Controller/manager_configure3.pm perl/help.pl lib/JawnOS/Domain/Ai.pm
# covers:    the appointment command surface end to end: a deterministic spoken
#           "stop <app>" plan (reserved transport/timer/studio words stay with
#           their own lanes), a staged create with type stop written as a finished
#           record rather than as a movement that closes a session, one promote
#           per staged row, update/delete/stop lookup by app name when the row's
#           construct id is another machine's, scheduled stop arming and undo, and
#           Configure's Stop all closing only open sessions at or before the press.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(decode_json);
use JawnOSTest;

local $ENV{HOME} = sandbox();

require JawnOS::Domain::Loader;
require './perl/help.pl';
require 'JawnOS/Manager/Part01.pm';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';
require(root() . '/lib/JawnOS/Controller/manager_configure3.pm');

subs::preload($_) for qw(
	update_database db_insert db_select db_update db_query db_delete
	setting_grabber setting_setter rightNow device_setter random_string_creator
	format_name unformat_name guide_duration_ms guide_when_ms guide_stop_when
	guide_open_target guide_find_target guide_stage_appointment guide_stage_update
	guide_stage_delete guide_stop_appointment guide_promote_staged
	guide_undo_appointment
	guide_request_app guide_resolve_action appt_toggle_checker appt_alarm_setter
);

my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { $NOW };
local *subs::device_setter = sub { 'computer' };
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'appt-audit' });
subs::update_database({});

# ------------------------------------------------------------ stop plan
{
	subs::setting_setter({ app => 'me', setting => 'guide_undo', value => '[]' });
	local *subs::appointment_names = sub { { testing => 1, sausages => 1, walk => 1, music => 1, laydown => 1 } };
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9]+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};
	local *subs::guide_name_normalize = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^\p{L}\p{N}]+//g;
		return $s;
	};
	local *subs::guide_aka_read = sub { {} };
	local *subs::guide_aliases_read = sub { {} };
	my $plan = help::stop_intent_plan('stop testing');
	is($plan->{'action'} // '', 'stop', 'stop testing is a stop action');
	is($plan->{'app'} // '', 'testing', 'for testing');
	ok($plan->{'final'}, 'and ends the turn');
	$plan = help::stop_intent_plan('stop the testing appointment please');
	is($plan->{'app'} // '', 'testing', 'a named appointment still names the app');
	$plan = help::stop_intent_plan('Stop, lay down.');
	is($plan->{'app'} // '', 'laydown', 'a comma after stop and the spaced app name still resolve');
	$plan = help::stop_intent_plan('Stop the lay down point.');
	is($plan->{'app'} // '', 'laydown', 'a trailing misheard word does not hide the app');
	$plan = help::stop_intent_plan('Hey, drum. Stop, lay down.');
	is($plan->{'app'} // '', 'laydown', 'a misheard wake greeting before the command is skipped');
	ok(!help::stop_intent_plan("Don't stop lay down"), 'a negated stop does not stop');
	$plan = help::stop_intent_plan('stop');
	is($plan->{'action'} // '', 'say', 'a bare stop asks what to stop');
	like($plan->{'text'} // '', qr/stop/, 'naming the missing app');
	ok(!help::stop_intent_plan('stop music'), 'stop music stays with the transport lane');
	ok(!help::stop_intent_plan('stop a timer'), 'stop a timer stays with Clock');
	ok(!help::stop_intent_plan('stop studio'), 'stop studio stays with the Studio transport');
	ok(!help::stop_intent_plan('stop testing and start sausages'), 'a compound is not guessed');
	ok(!help::stop_intent_plan('stop frobnicate'), 'an unknown app declines');
	my $transport = help::media_intent_plan('Keep drawing. Stop music.');
	is($transport->{'action'} // '', 'app', 'a greeting before stop music still reaches the transport lane');
	is($transport->{'app'} // '', 'music', 'and names the Music app');
	is($transport->{'do'} // '', 'transport', 'as the transport action');
	is($transport->{'params'}{'action'} // '', 'stop', 'with stop');
	$transport = help::media_intent_plan('Hey drum, resume music.');
	is($transport->{'action'} // '', 'app', 'a greeting before resume music reaches the transport lane too');
	is($transport->{'params'}{'action'} // '', 'play', 'and resume is the proven transport play step');
}

# ------------------------------------------------------------ staged promote
{
	package AuditStagedRes;
	sub new { my ($class, $row) = @_; return bless { row => $row }, $class }
	sub hash { return $_[0]->{'row'} }
	sub hashes { return [ $_[0]->{'row'} ] }
	package main;

	my (@writes, @updates, @landed);
	my $staged;
	my $appt_landed;
	{
		no warnings 'redefine';
		local *subs::db_select = sub {
			my ($table) = @_;
			return AuditStagedRes->new($staged) if ($table // '') eq 'staged_appointments';
			return AuditStagedRes->new($appt_landed) if ($table // '') eq 'appointments';
			return AuditStagedRes->new(undef);
		};
		local *subs::db_update = sub { push @updates, [ @_ ]; return 1 };
		local *subs::random_string_creator = sub { return 'real-new-uuid' };
		local *Manager::appointment_writer = sub {
			my ($c, $row) = @_;
			push @writes, { %{$row} };
			$appt_landed = { uuid => $row->{'uuid'} };
			return { uuid => $row->{'uuid'}, app => $row->{'app'} };
		};
		local *Manager::delete_app = sub { push @landed, [ @_ ]; return 1 };
		local *Manager::guide_refresh_app = sub { return 1 };
		local *subs::appt_toggle_checker = sub { return 1 };
		local *subs::db_insert = sub { return 1 };

		# A staged proposal is promoted once.
		@writes = ();
		$staged = { uuid => 's1', status => 'promoted', kind => 'create', app => 'testing', type => 'start', timestamp => $NOW + 60_000 };
		my $r = Manager::guide_promote_staged(undef, 's1');
		like($r->{'error'} // '', qr/already handled/, 'a promoted row is not promoted again');
		is(scalar @writes, 0, 'and writes nothing');

		# A create with type stop is a finished record - the writer must insert it.
		@writes = ();
		@updates = ();
		$staged = { uuid => 's2', status => 'pending', kind => 'create', app => 'testing', type => 'stop',
			timestamp => $NOW - 60_000, title => 'logged it', notes => '', data => '', duration => '' };
		my $stop_row = Manager::guide_promote_staged(undef, 's2');
		is($stop_row->{'promoted'} // '', 's2', 'a stop create is promoted');
		is(scalar @writes, 1, 'the writer is called once');
		is($writes[0]{'type'}, 'stop', 'as a stop');
		ok($writes[0]{'completed_row'}, 'with the finished-record flag, not as a session to close');
		is($updates[0][1]{'status'}, 'promoted', 'and the staged row is marked promoted');

		# A create with type start has no completed_row flag and reads the row back.
		@writes = ();
		$staged = { uuid => 's3', status => 'pending', kind => 'create', app => 'testing', type => 'start',
			timestamp => $NOW + 3600_000, title => 'ahead', notes => '', data => '', duration => '-60000' };
		my $start_row = Manager::guide_promote_staged(undef, 's3');
		is($start_row->{'promoted'} // '', 's3', 'a start create is promoted');
		ok(!exists $writes[0]{'completed_row'}, 'a start is not marked as a finished record');
	}
}

# ------------------------------------------------------------ update/delete/stop/undo
{
	my $app = 'audit_app';
	subs::db_query('delete from appointments where app = ?', $app);
	subs::db_query('delete from staged_appointments where app = ?', $app);
	subs::db_query('delete from appointment_log where app = ?', $app);
	subs::setting_setter({ app => 'me', setting => 'guide_undo', value => '[]' });

	subs::db_insert('appointments', {
		app => $app, app_uuid => 'phone-uuid', uuid => 'a-open', type => 'start',
		timestamp => $NOW - 3_600_000, stop_seen => undef, notes => 'open',
		server_time => $NOW - 3_600_000, ost => $NOW - 3_600_000,
	});
	subs::db_insert('appointments', {
		app => $app, app_uuid => 'other-uuid', uuid => 'a-latest', type => 'stop',
		timestamp => $NOW - 100_000, stop_seen => 'yes', notes => 'latest',
		duration => -300_000, server_time => $NOW - 100_000, ost => $NOW - 100_000,
	});

	my (@writes, @refreshed, @alarms, @deleted);
	local *Manager::appointment_writer = sub {
		my ($c, $row) = @_;
		push @writes, { %{$row} };
		return { app => $row->{'app'}, uuid => $row->{'uuid'} };
	};
	local *Manager::guide_refresh_app = sub { push @refreshed, [ @_ ]; return 1 };
	local *subs::appt_toggle_checker = sub { return 1 };
	local *subs::appt_alarm_setter = sub { push @alarms, { %{$_[0]} }; return 1 };
	local *Manager::delete_app = sub { push @deleted, [ @_ ]; return 1 };

	# Update stages the newest row by name even though its id is another machine's.
	my $upd = Manager::guide_stage_update(undef, {
		app => $app, app_uuid => 'local-uuid', delay => '10 minutes',
	});
	is($upd->{'kind'} // '', 'update', 'update stages a change');
	my $staged = subs::db_select('staged_appointments', undef, { uuid => $upd->{'staged'} })->hash;
	is($staged->{'target_uuid'}, 'a-latest', 'for the newest row of the app, despite its foreign app_uuid');
	my $changes = decode_json($staged->{'changes'});
	is($changes->{'timestamp'}, ($NOW - 100_000) + 600_000, 'ten minutes later');
	my $promoted = Manager::guide_promote_staged(undef, $upd->{'staged'});
	ok($promoted->{'promoted'}, 'the update promotes');
	my $updated = subs::db_select('appointments', undef, { uuid => 'a-latest' })->hash;
	is($updated->{'timestamp'}, ($NOW - 100_000) + 600_000, 'and the row moves');
	my $undone = Manager::guide_undo_appointment(undef);
	ok($undone->{'ok'}, 'undo of the update succeeds');
	$updated = subs::db_select('appointments', undef, { uuid => 'a-latest' })->hash;
	is($updated->{'timestamp'}, $NOW - 100_000, 'and restores the old time');

	# Delete stages by name/id and promotes through delete_app.
	my $del = Manager::guide_stage_delete(undef, {
		app => $app, app_uuid => 'local-uuid', which => 'last',
	});
	is($del->{'kind'} // '', 'delete', 'delete stages a proposal');
	my $del_row = subs::db_select('staged_appointments', undef, { uuid => $del->{'staged'} })->hash;
	is($del_row->{'target_uuid'}, 'a-latest', 'picking the last row by name and id');
	my $del_promoted = Manager::guide_promote_staged(undef, $del->{'staged'});
	ok($del_promoted->{'promoted'}, 'the delete promotes');
	is($deleted[0][0], $app, 'delete_app is called for the app');
	is($deleted[0][1], 'a-latest', 'and the named row');

	# Stop now names the open session even though its app_uuid is the phone's.
	@writes = ();
	my $stopped = Manager::guide_stop_appointment(undef, {
		app => $app, app_uuid => 'local-uuid', when => '', title => '',
	});
	is($stopped->{'ok'}, 1, 'stop reports ok');
	is($writes[0]{'uuid'}, 'a-open', 'and closes the open row found by app name');
	is($writes[0]{'type'}, 'stop', 'as a stop');

	# A stop in ten minutes writes the scheduled stop_timestamp and arms the alarm.
	@writes = ();
	@alarms = ();
	my $scheduled = Manager::guide_stop_appointment(undef, {
		app => $app, app_uuid => 'local-uuid', when => 'in 10 minutes', title => '',
	});
	is($scheduled->{'ok'}, 1, 'a scheduled stop reports ok');
	is(scalar @writes, 0, 'and does not close the session immediately');
	my $open = subs::db_select('appointments', undef, { uuid => 'a-open' })->hash;
	is($open->{'stop_timestamp'}, $NOW + 600_000, 'its stop_timestamp is armed ten minutes ahead');
	ok(!defined $open->{'stop_seen'}, 'and it stays open until then');
	is($alarms[0]{'uuid'} // '', 'a-open', 'the alarm clock is handed the row');
}

# ------------------------------------------------------------ stop all (Configure)
{
	package AuditAllCtx;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}{ $_[1] } }
	sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'text'}; return 1 }
	package AuditAllRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
	package main;

	my (@sql, @args, @updates, @stock, @themes);
	{
		no warnings 'redefine';
		local *subs::db_query = sub {
			my ($sql, @a) = @_;
			push @sql, $sql;
			push @args, \@a;
			return AuditAllRows->new([
				{ app => 'one', uuid => 'u1', type => 'start', timestamp => $NOW - 60_000, duration => 0, quantity => 2, unit => 'each' },
				{ app => 'two', uuid => 'u2', type => 'record', timestamp => $NOW - 30_000, duration => 0, quantity => 1, unit => 'each' },
			]);
		};
		local *subs::db_update = sub { push @updates, [ @_ ]; return 1 };
		local *Manager::appointment_stock_movement = sub { push @stock, [ @_ ]; return 1 };
		local *subs::appointment_theme_push = sub { push @themes, 1; return 1 };
		local *subs::database_grabber = sub { return (undef, undef, undef) };

		my $c = AuditAllCtx->new(param => { timestamp => $NOW });
		Manager::action_16761($c);
		is($c->{'rendered'}, 'ok', 'Stop all answers ok');
		like($sql[0] // '', qr/\(type = \? or type = \?\) and stop_seen is null and timestamp <= \?/,
			'it selects only open start/record rows at or before the press');
		is_deeply($args[0], [ 'record', 'start', $NOW ], 'with the right binds');
		is(scalar @updates, 2, 'both running sessions are closed');
		for my $u ( @updates ) {
			is($u->[1]{'type'}, 'stop', 'closed as a stop');
			is($u->[1]{'stop_timestamp'}, $NOW, 'at the press time');
			is($u->[1]{'stop_seen'}, 'yes', 'and marked seen');
		}
		is(scalar @stock, 1, 'a start row moves stock once');
		is(scalar @themes, 1, 'and the theme repaints');

		# A missing timestamp is read as now, not compared as text.
		@sql = (); @args = (); @updates = ();
		my $c2 = AuditAllCtx->new(param => {});
		Manager::action_16761($c2);
		is_deeply($args[0], [ 'record', 'start', $NOW ], 'a missing timestamp defaults to now');
	}
}

done_testing();
