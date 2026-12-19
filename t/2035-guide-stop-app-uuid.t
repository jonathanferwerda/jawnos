# tests-for: lib/JawnOS/Manager/Part29.pm
# covers:    Guide appointment lookup (stop/update/delete) matches the app's rows
#           whether the row carries this machine's construct id or another
#           machine's. "stop Facebook" while Facebook was running on a session
#           started from the phone (row app_uuid iiX0, local construct_uuid B04K)
#           found nothing and answered "nothing of Facebook is running to stop".
#           Matching the app name as well as the stable id finds that session;
#           guide_open_target still picks the oldest open row and
#           guide_find_target still picks the newest row.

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

require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part01.pm';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	guide_resolve_action guide_resolve_target guide_request_app guide_open_target
	guide_stop_appointment guide_appointment_identity guide_find_target
	guide_resolve_when format_name unformat_name rightNow device_setter
	db_insert db_select db_update db_query random_string_creator
	setting_setter setting_grabber update_database
);

my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { $NOW };
local *subs::device_setter = sub { 'computer' };

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'stop-app-uuid-test' });
subs::update_database({});
subs::db_query("delete from appointments where app = ?", 'facebook');
subs::db_query("delete from settings where app = ?", 'facebook');

subs::setting_setter({ app => 'facebook', setting => 'construct_uuid', value => 'B04K-here', device => 'all' });
subs::db_insert('appointments', {
	app => 'facebook', app_uuid => 'iiX0-phone', uuid => 'open-fb', type => 'start',
	timestamp => $NOW - 60_000, stop_seen => undef,
	server_time => $NOW - 60_000, ost => $NOW - 60_000,
});

# The model's action resolves to this machine's app id, but the running row was
# written by the phone and carries the phone's id.
my $action = subs::guide_resolve_action({ action => 'stop', app => 'Facebook' }, conversation => '');
is($action->{'action'}, 'stop', 'the stop action stays a stop');
is($action->{'app'}, 'facebook', 'the app resolves to facebook');
is($action->{'app_uuid'}, 'B04K-here', 'and carries this machine\'s construct id');

my $resolved = Manager::guide_request_app($action->{'app'}, $action->{'app_uuid'});
is($resolved->{'ok'}, 1, 'the stop route resolves the app');
is($resolved->{'app'}, 'facebook', 'to facebook');

my $open = Manager::guide_open_target($resolved->{'app'}, $resolved->{'uuid'});
ok($open, 'the running session is found even though its app_uuid is the phone\'s');
is($open->{'uuid'}, 'open-fb', 'and it is the open facebook session');

my ($writer_args, $writes);
{
	local *Manager::appointment_writer = sub {
		my ($c, $args) = @_;
		$writer_args = $args;
		$writes = ($writes || 0) + 1;
		return { app => $args->{'app'}, uuid => $args->{'uuid'} };
	};
	local *Manager::guide_refresh_app = sub { return 1 };
	my $out = Manager::guide_stop_appointment(undef, {
		app => $resolved->{'app'}, app_uuid => $resolved->{'uuid'}, when => '', title => '',
	});
	is($out->{'ok'}, 1, 'the Guide stop reports ok');
	is($writes, 1, 'and closes the running session');
	is($writer_args->{'uuid'}, 'open-fb', 'naming the session it found');
	is($writer_args->{'type'}, 'stop', 'as a stop');
}

# The newest-row lookup behind update/delete uses the same identity.
my $latest = Manager::guide_find_target('facebook', { app_uuid => 'B04K-here' });
is(($latest->{'uuid'} // ''), 'open-fb', 'the newest facebook row is found by name as well as id');

# The stable id still matches a row whose app key has moved on (a rename), while
# a current app name still answers its own newest row under an unrelated id.
subs::db_insert('appointments', {
	app => 'old_facebook_key', app_uuid => 'B04K-here', uuid => 'renamed-row', type => 'stop',
	timestamp => $NOW - 1_000, stop_seen => 'yes',
	server_time => $NOW - 1_000, ost => $NOW - 1_000,
});
my $by_id = Manager::guide_find_target('new_facebook_key', { app_uuid => 'B04K-here' });
is(($by_id->{'uuid'} // ''), 'renamed-row', 'a row is still found by its stable id under a new app key');
my $by_name = Manager::guide_find_target('facebook', { app_uuid => 'unrelated-id' });
is(($by_name->{'uuid'} // ''), 'open-fb', 'the app name chooses its own newest row even when the id differs');

done_testing();
