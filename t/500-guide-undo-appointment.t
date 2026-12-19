# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Part05.pm lib/JawnOS/Manager/Part32.pm lib/JawnOS/Controller/manager_misc7.pm lib/JawnOS/Controller/manager_misc12.pm templates/appointment_details.html.ep public/js/manager/manager/10_appointment_edit.js public/js/manager/manager/06_appointment_distance.js lib/JawnOS/Domain/Access.pm lib/JawnOS/Domain/Migrations.pm database/schema.sql lib/JawnOS/Routes/manager_misc7.pm perl/help/topics_functions.pl perl/help/topics_features.pl
# covers:    An appointment's own change log: every create, update, stop and delete
#           keeps the fields before and after; an undo restores the before side and
#           is written as its own entry, so undoing the undo restores the change
#           again; the Guide's undo reads the newest log entry rather than a stale
#           stack.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

local $ENV{HOME} = sandbox();

require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Manager/Part05.pm';
require 'JawnOS/Manager/Part32.pm';
my $real_delete_app = \&Manager::delete_app;

subs::preload($_) for qw(
	update_database db_insert db_select db_update db_query db_delete
	setting_grabber setting_setter rightNow device_setter random_string_creator
	format_name unformat_name appt_toggle_checker
);

my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { return $NOW };
local *subs::device_setter = sub { return 'computer' };
local *subs::appt_toggle_checker = sub { return 1 };
local *Manager::guide_refresh_app = sub { return 1 };
local *Manager::delete_app = sub {
	my ($app, $uuid) = @_;
	subs::db_delete('appointments', { uuid => $uuid });
	return { status => 'stop' };
};
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'appt-log-test' });
subs::update_database({});

sub reset_rows {
	subs::db_query('delete from appointments');
	subs::db_query('delete from appointment_log');
	$NOW = 1_800_000_000_000;
}
sub log_rows {
	return subs::db_query('select * from appointment_log order by rowid asc')->hashes || [];
}

# ------------------------------------------------------------ empty log
reset_rows();
my $r = Manager::guide_undo_appointment(undef);
ok(!$r->{'ok'}, 'an empty log is not a success');
like($r->{'error'} // '', qr/nothing to undo/, 'and says there is nothing to undo');

# ------------------------------------------------------------ update undo and undo-of-undo
reset_rows();
my $row = {
	uuid => 'u1', app => 'shower', type => 'start', timestamp => 1000,
	duration => -600000, notes => 'before', seen => 'yes', stop_seen => undef,
	server_time => 1000, ost => 1000,
};
subs::db_insert('appointments', $row);
my $before = subs::db_select('appointments', undef, { uuid => 'u1' })->hash;
subs::db_update('appointments', { timestamp => 2000, notes => 'after', server_time => 2000 }, { uuid => 'u1' });
my $after = subs::db_select('appointments', undef, { uuid => 'u1' })->hash;
my $entry = Manager::appointment_log_record({
	appointment_uuid => 'u1', before => $before, after => $after,
	kind => 'update', source => 'guide', title => 'move the "Shower" appointment',
});
ok($entry, 'an update writes a log entry');
my $logs = log_rows();
is(scalar @{$logs}, 1, 'one log row exists');
is($logs->[0]{'kind'}, 'update', 'the kind is update');
is($logs->[0]{'summary'}, 'move the "Shower" appointment', 'the summary is kept');
my $saved_before = decode_json_local($logs->[0]{'before'});
my $saved_after = decode_json_local($logs->[0]{'after'});
is($saved_before->{'timestamp'}, 1000, 'the before snapshot holds the old time');
is($saved_after->{'timestamp'}, 2000, 'the after snapshot holds the new time');

$r = Manager::guide_undo_appointment(undef);
ok($r->{'ok'}, 'undoing the newest change succeeds');
is($r->{'summary'}, 'put back the "Shower" appointment', 'the reply names what came back');
my $restored = subs::db_select('appointments', undef, { uuid => 'u1' })->hash;
is($restored->{'timestamp'}, 1000, 'the old time is restored');
is($restored->{'notes'}, 'before', 'the old note is restored');
$logs = log_rows();
is(scalar @{$logs}, 2, 'the undo is its own log entry');
is($logs->[1]{'kind'}, 'undo', 'with kind undo');
is($logs->[1]{'undo_of'}, $entry, 'and names the entry it undid');

# Undoing the undo restores the change again.
$r = Manager::guide_undo_appointment(undef);
ok($r->{'ok'}, 'undoing the undo succeeds');
$restored = subs::db_select('appointments', undef, { uuid => 'u1' })->hash;
is($restored->{'timestamp'}, 2000, 'the undo entry is itself restorable');
is($restored->{'notes'}, 'after', 'putting the change back');
is(scalar @{log_rows()}, 3, 'and the restore is logged too');

# ------------------------------------------------------------ create and delete undo
reset_rows();
subs::db_insert('appointments', {
	uuid => 'u2', app => 'laundry', type => 'start', timestamp => 3000,
	server_time => 3000, ost => 3000,
});
my $created = subs::db_select('appointments', undef, { uuid => 'u2' })->hash;
Manager::appointment_log_record({ appointment_uuid => 'u2', before => undef, after => $created, kind => 'create', source => 'guide' });
$r = Manager::guide_undo_appointment(undef);
ok($r->{'ok'} && $r->{'removed'}, 'undoing a create removes the appointment');
ok(!subs::db_select('appointments', undef, { uuid => 'u2' })->hash, 'the created row is gone');
$r = Manager::guide_undo_appointment(undef);
ok($r->{'ok'} && !$r->{'removed'}, 'undoing that restores it');
my $back = subs::db_select('appointments', undef, { uuid => 'u2' })->hash;
ok($back && $back->{'app'} eq 'laundry' && $back->{'timestamp'} eq '3000', 'the row comes back with its fields');

# ------------------------------------------------------------ delete undo
reset_rows();
subs::db_insert('appointments', {
	uuid => 'u3', app => 'sleep', type => 'stop', timestamp => 4000,
	duration => -5000, stop_timestamp => 9000, stop_seen => 'yes', seen => 'yes',
	notes => '', app_uuid => 'sleep-uuid', server_time => 9000, ost => 4000,
});
my $deleted = subs::db_select('appointments', undef, { uuid => 'u3' })->hash;
Manager::appointment_log_record({ appointment_uuid => 'u3', before => $deleted, after => undef, kind => 'delete', source => 'guide' });
subs::db_delete('appointments', { uuid => 'u3' });
$r = Manager::guide_undo_appointment(undef);
ok($r->{'ok'}, 'undoing a delete succeeds');
my $put_back = subs::db_select('appointments', undef, { uuid => 'u3' })->hash;
ok($put_back, 'the deleted row is re-inserted');
is($put_back->{'type'}, 'stop', 'with its type');
is($put_back->{'timestamp'}, 4000, 'and its time');
is($put_back->{'stop_timestamp'}, 9000, 'and its stop');
is($put_back->{'stop_seen'}, 'yes', 'and its stop seen flag');
is($put_back->{'app_uuid'}, 'sleep-uuid', 'and its app identity');

# ------------------------------------------------------------ newest change wins
reset_rows();
subs::db_insert('appointments', { uuid => 'u4', app => 'walk', type => 'start', timestamp => 5000, server_time => 5000, ost => 5000 });
subs::db_insert('appointments', { uuid => 'u5', app => 'cook', type => 'start', timestamp => 6000, server_time => 6000, ost => 6000 });
my $b4 = subs::db_select('appointments', undef, { uuid => 'u4' })->hash;
my $b5 = subs::db_select('appointments', undef, { uuid => 'u5' })->hash;
Manager::appointment_log_record({
	appointment_uuid => 'u4', before => $b4, after => { %$b4, timestamp => 5500 },
	kind => 'update', source => 'guide', timestamp => 100,
});
Manager::appointment_log_record({
	appointment_uuid => 'u5', before => $b5, after => { %$b5, timestamp => 6500 },
	kind => 'update', source => 'guide', timestamp => 200,
});
subs::db_update('appointments', { timestamp => 5500 }, { uuid => 'u4' });
subs::db_update('appointments', { timestamp => 6500 }, { uuid => 'u5' });
$r = Manager::guide_undo_appointment(undef);
ok($r->{'ok'}, 'undo reads the newest appointment change');
my $u4 = subs::db_select('appointments', undef, { uuid => 'u4' })->hash;
my $u5 = subs::db_select('appointments', undef, { uuid => 'u5' })->hash;
is($u4->{'timestamp'}, 5500, 'the older change is left alone');
is($u5->{'timestamp'}, 6000, 'and the newest is put back');

# ------------------------------------------------------------ the log is shown and has a route
my $tpl = do { local $/; open(my $fh, '<', 'templates/appointment_details.html.ep') or die $!; <$fh> };
like($tpl, qr/class="appointment_list_toggle hover" list="log"/, 'appointment_details offers a Log button');
like($tpl, qr/class="appointment_log_undo hover"/, 'and each log entry has an Undo button');
my $routes = do { local $/; open(my $fh, '<', 'lib/JawnOS/Routes/manager_misc7.pm') or die $!; <$fh> };
like($routes, qr{/manager/appointment_log/undo}, 'the log undo route is registered');


# ------------------------------------------------------------ the writer logs create and stop
{
	package WriterRes;
	sub new { my ($class, $row) = @_; return bless { row => $row }, $class }
	sub hash { return $_[0]->{'row'} }
	sub hashes { my $r = $_[0]->{'row'}; return $r ? [ $r ] : [] }
	package WriterCtx;
	sub new { bless {}, shift }
	sub param { return undef }
	sub req { return bless {}, 'WriterReq' }
	package main;

	my (@log_calls, @inserted);
	my $db_row;
	{
		no warnings 'redefine';
		local *subs::database_grabber = sub { return (undef, undef, undef) };
		local *subs::setting_initializer = sub { return { app => $_[0], duration => 0 } };
		local *subs::typesetter = sub { return ($_[0], undef) };
		local *subs::settings_grabber = sub { return {} };
		local *subs::setting_grabber = sub { return {} };
		local *subs::usual_appointment_maker = sub { return ({}, {}, undef, undef) };
		local *subs::db_select = sub {
			my ($table) = @_;
			return WriterRes->new(($table // '') eq 'appointments' ? $db_row : undef)->new_hashes;
		};
		# WriterRes needs hashes for non-hash use; keep the row response simple.
		no warnings 'redefine';
		local *WriterRes::new_hashes = sub { return $_[0] };
		local *subs::db_insert = sub {
			my ($table, $row) = @_;
			push @inserted, { %$row } if ($table // '') eq 'appointments';
			$db_row = { %$row } if ($table // '') eq 'appointments';
			return 1;
		};
		local *subs::db_update = sub {
			my ($table, $set, $where) = @_;
			$db_row = { %{$db_row || {}}, %{$set} } if ($table // '') eq 'appointments' && $db_row;
			return 1;
		};
		local *subs::stop_target_row = sub { return $db_row };
		local *subs::cache_delete = sub { return 1 };
		local *subs::appt_header_printer = sub { return ('header', []) };
		local *subs::source_header_printer = sub { return 1 };
		local *subs::unformat_name = sub { return $_[0] };
		local *subs::ago_calc = sub { return 1 };
		local *subs::appointment_theme_push = sub { return 1 };
		local *subs::visibility_cache_clear = sub { return 1 };
		local *subs::lockdown_sweep = sub { return 1 };
		local *subs::silence_appointment_settle = sub { return 1 };
		local *subs::clock_appointment_sync = sub { return 1 };
		local *subs::subprocessor = sub { return 1 };
		local *subs::remote_relay_request = sub { return 1 };
		local *subs::destination_relay = sub { return 1 };
		local *subs::intelligent_automation_toggle = sub { return 1 };
		local *subs::embedded_app_deleter = sub { return 1 };
		local *subs::session_duration_learn = sub { return 1 };
		local *subs::evaluation_run_trigger = sub { return 1 };
		local *subs::remote_available_announce_action = sub { return 1 };
		local *subs::signatorial_designer = sub { return 'origin' };
		local *subs::controller_builder = sub { return WriterCtx->new };
		local *Manager::warranty_resolve = sub { return 1 };
		local *Manager::warehouse_money_mirror = sub { return 1 };
		local *Manager::embedded_app_deleter = sub { return 1 };
		local *Manager::record_source_param = sub { return undef };
		local *Manager::budget_runner = sub { return 1 };
		local *Manager::appointment_log_record = sub { push @log_calls, { %{$_[0]} }; return 'entry'; };
		local *Websocket::send = sub { return 1 };
		local *Websocket::console_command = sub { return [ @_ ] };

		$NOW = 1_800_000_000_000;
		$db_row = undef;
		Manager::appointment_writer(WriterCtx->new, {
			uuid => 'w1', app => 'shower', type => 'start', timestamp => $NOW - 1000,
			server_time => $NOW, source => 'guide',
		});
		is(scalar @log_calls, 1, 'a writer create writes one log entry');
		is($log_calls[0]{'kind'}, 'create', 'as a create');
		is($log_calls[0]{'source'}, 'guide', 'with the Guide as its source');
		ok(!defined $log_calls[0]{'before'}, 'and no before side');

		@log_calls = ();
		$db_row = {
			uuid => 'w1', app => 'shower', type => 'start', timestamp => $NOW - 1000,
			duration => undef, stop_seen => undef, stop_timestamp => undef,
			notes => 'shower', server_time => $NOW - 1000, ost => $NOW - 1000,
		};
		Manager::appointment_writer(WriterCtx->new, {
			uuid => 'w1', app => 'shower', type => 'stop', timestamp => $NOW,
			server_time => $NOW, log_source => 'guide',
		});
		is(scalar @log_calls, 1, 'a writer stop writes one log entry');
		is($log_calls[0]{'kind'}, 'update', 'as an update');
		is($log_calls[0]{'source'}, 'guide', 'keeping the Guide source');
		ok(ref $log_calls[0]{'before'} eq 'HASH', 'with the open row as its before side');
		is($log_calls[0]{'after'}{'type'}, 'stop', 'and the stopped row as its after side');
	}
}


# ------------------------------------------------------------ delete_app logs a manual or Guide delete
{
	package DelRes;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class }
	sub hashes { return $_[0]->{'rows'} }
	sub hash { return $_[0]->{'rows'}->[0] }
	package main;

	my @log_calls;
	{
		no warnings 'redefine';
		local *subs::rightNow = sub { return $NOW };
		local *subs::db_select = sub {
			my ($table, $cols, $where) = @_;
			return DelRes->new([ { app => 'sleep', uuid => 'd1', server_time => $NOW, type => 'stop', source => 'press' } ])
				if $where && defined $where->{'uuid'};
			return DelRes->new([]);
		};
		local *subs::db_update = sub { return 1 };
		local *subs::db_delete = sub { return 1 };
		local *subs::db_query = sub { return DelRes->new([ { n => 1 } ]) };
		local *subs::vacuum = sub { return 1 };
		local *subs::log_writer = sub { return 1 };
		local *subs::source_model_option_remove = sub { return 1 };
		local *subs::appt_header_printer = sub { return 1 };
		local *subs::subprocessor = sub { return 1 };
		local *Manager::delete_app = $real_delete_app;
		local *Manager::invoice_payment_deleter = sub { return 1 };
		local *Manager::embedded_app_deleter = sub { return 1 };
		local *Manager::delete_file = sub { return 1 };
		local *Manager::deletion_registration = sub { return 1 };
		local *Manager::budget_runner = sub { return 1 };
		local *Manager::appointment_log_record = sub { push @log_calls, { %{$_[0]} }; return 'entry'; };
		local *Websocket::send = sub { return 1 };
		local *Websocket::console_command = sub { return {} };
		&Manager::delete_app('sleep', 'd1', $NOW, 'manual delete', 1, 0);
		is(scalar @log_calls, 1, 'a manual delete writes one log entry');
		is($log_calls[0]{'kind'}, 'delete', 'as a delete');
		is($log_calls[0]{'before'}{'uuid'}, 'd1', 'keeping the whole row as before');
		ok(!defined $log_calls[0]{'after'}, 'and no after side');
		is($log_calls[0]{'source'}, 'press', 'from the manual delete source');

		@log_calls = ();
		&Manager::delete_app('sleep', 'd1', $NOW, 'guide', 1, 0);
		is($log_calls[0]{'source'}, 'guide', 'a Guide delete marks the Guide source');
	}
}

sub decode_json_local {
	require Mojo::JSON;
	return Mojo::JSON::decode_json($_[0]);
}

done_testing();
