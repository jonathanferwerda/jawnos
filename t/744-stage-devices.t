# tests-for: lib/JawnOS/Stage/Devices.pm lib/JawnOS/Stage/Driver.pm lib/JawnOS/Controller/manager_stage.pm lib/JawnOS/Routes/manager_stage.pm templates/apps/stage.html.ep perl/help/topics_apps.pl
# covers:    The first Stage device registry and the IR driver: the table-backed
#            store (list/get/save), validation and normalization, an empty registry,
#            a partial save and its version, stale-version refusal, the page listing
#            a stored device and saying "No devices yet", the three new routes and
#            their access classification, the IR step through a localized
#            subs::remote_send (applied + assumed, a value mapping, a default
#            remote), and the named failures (missing device, undeclared capability,
#            missing remote, sent=0, unsupported driver).

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use JawnOS::Stage::Devices ();
use JawnOS::Stage::Driver ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer access_app_for_path db_query db_delete
	random_string_creator tombstone_writer
);

require "$root/perl/help.pl";
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_stage.pm';

{
	package FakeStageDevicesC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, json => undef, render => {}, template => undef }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'};
		return $self;
	}
	sub render_to_string {
		my ($self, %args) = @_;
		$self->{'render'} = { %args };
		$self->{'template'} = $args{'template'};
		return '<div id="stage" app="stage"></div>';
	}
}
package main;

# Start from an empty registry so the empty-state assertions are real, not an
# accident of the live snapshot the sandbox copies.
subs::setting_setter({
	app => 'stage', setting => 'stage_device', device => 'all', value => '[]',
});
JawnOS::Stage::Devices::stage_device_list();   # ensure the table, drain any old row
subs::db_query('delete from stage_device');

# ------------------------------------------------------------ empty registry
is_deeply(JawnOS::Stage::Devices::stage_device_list(), [],
	'an absent/empty row is an empty registry');
ok(!JawnOS::Stage::Devices::stage_device_get('tv'),
	'no device is found in an empty registry');

# ------------------------------------------------------------- save and read
my $saved = JawnOS::Stage::Devices::stage_device_save({
	name            => 'Living Room TV',
	room            => 'Living Room',
	kind            => 'TV',
	driver          => 'IR',
	host            => 'microcontroller',
	address         => 'chip-1',
	credentials_ref => 'credentials/living-room-tv',
	capabilities    => [ 'Power', 'Input', 'power' ],
	remotes         => { power => 'TV Power', input_hdmi1 => 'HDMI 1' },
	state           => { power => 'off' },
	state_scope     => 'host',
	position        => 3,
});
ok($saved->{'ok'}, 'a device saves');
is($saved->{'device'}{'name'}, 'living_room_tv', 'the stored name is the house spelling');
is($saved->{'device'}{'room'}, 'living_room', 'the room is normalized');
is($saved->{'device'}{'kind'}, 'tv', 'the kind is normalized');
is($saved->{'device'}{'driver'}, 'ir', 'the driver is normalized');
is_deeply($saved->{'device'}{'capabilities'}, [ 'power', 'input' ],
	'capabilities are normalized and de-duplicated');
is($saved->{'device'}{'remotes'}{'power'}, 'TV Power',
	'the learned remote keeps the captured spelling');
is($saved->{'device'}{'state_scope'}, 'host', 'state scope is kept');
is($saved->{'device'}{'position'}, 3, 'position is kept');
is($saved->{'device'}{'version'}, 1, 'a new device starts at version 1');
is($saved->{'count'}, 1, 'the registry has one device');

is(JawnOS::Stage::Devices::stage_device_get('living_room_tv')->{'name'},
	'living_room_tv', 'a device is found by its stored name');
is(JawnOS::Stage::Devices::stage_device_get('Living Room TV')->{'name'},
	'living_room_tv', 'and by the name a person reads');
is(JawnOS::Stage::Devices::stage_device_get('living room tv', 'the living room')->{'name'},
	'living_room_tv', 'the room matches with or without "the"');
ok(!JawnOS::Stage::Devices::stage_device_get('living room tv', 'kitchen'),
	'the wrong room does not find it');
ok(!JawnOS::Stage::Devices::stage_device_get('no such device'),
	'an unknown device is not found');

# ---------------------------------------------------------------- validation
{
	my $no_name = JawnOS::Stage::Devices::stage_device_save({ kind => 'tv', driver => 'ir' });
	is($no_name->{'ok'}, 0, 'a device without a name is refused');
	like($no_name->{'error'}, qr/needs a name/, 'and says why');

	my $bad_kind = JawnOS::Stage::Devices::stage_device_save({
		name => 'bad kind', kind => 'toaster', driver => 'ir',
	});
	is($bad_kind->{'ok'}, 0, 'an unknown kind is refused');
	like($bad_kind->{'error'}, qr/unknown device kind 'toaster'/, 'and names the kind');

	my $bad_driver = JawnOS::Stage::Devices::stage_device_save({
		name => 'bad driver', kind => 'tv', driver => 'telepathy',
	});
	is($bad_driver->{'ok'}, 0, 'an unknown driver is refused');
	like($bad_driver->{'error'}, qr/unknown device driver 'telepathy'/, 'and names it');

	my $bad_caps = JawnOS::Stage::Devices::stage_device_save({
		name => 'bad caps', kind => 'tv', driver => 'ir', capabilities => 'power',
	});
	is($bad_caps->{'ok'}, 0, 'capabilities must be a list');
	like($bad_caps->{'error'}, qr/capabilities must be a list/, 'and says so');

	my $bad_state = JawnOS::Stage::Devices::stage_device_save({
		name => 'bad state', kind => 'tv', driver => 'ir', state => 'on',
	});
	is($bad_state->{'ok'}, 0, 'state must be an object');

	my $bad_position = JawnOS::Stage::Devices::stage_device_save({
		name => 'bad position', kind => 'tv', driver => 'ir', position => 'first',
	});
	is($bad_position->{'ok'}, 0, 'position must be a number');

	my $bad_sound_kind = JawnOS::Stage::Devices::stage_device_save({
		name => 'bad sound kind', kind => 'amp', driver => 'sound', sound_kind => 'coaxial',
	});
	is($bad_sound_kind->{'ok'}, 0, 'an unknown sound_kind is refused');
	like($bad_sound_kind->{'error'}, qr/unknown sound_kind 'coaxial'/, 'and names it');

	is(scalar @{ JawnOS::Stage::Devices::stage_device_list() }, 1,
		'none of the refused saves wrote a device');
}

# -------------------------------------------------------------- partial save
my $partial = JawnOS::Stage::Devices::stage_device_save({
	name => 'living_room_tv', room => 'Den',
});
ok($partial->{'ok'}, 'a partial save succeeds');
is($partial->{'device'}{'room'}, 'den', 'it writes the field it names');
is($partial->{'device'}{'kind'}, 'tv', 'and keeps the kind it does not name');
is_deeply($partial->{'device'}{'capabilities'}, [ 'power', 'input' ],
	'and the capabilities');
is($partial->{'device'}{'remotes'}{'power'}, 'TV Power', 'and the learned remotes');
is($partial->{'device'}{'version'}, 2, 'and moves the version on');
is($partial->{'count'}, 1, 'without duplicating the device');

# A save that names a version the stored row has left must not write; one that
# omits the version keeps the old last-writer-wins behaviour.
my $stale_device = JawnOS::Stage::Devices::stage_device_save({
	name => 'living_room_tv', version => 1, room => 'attic',
});
is($stale_device->{'ok'}, 0, 'a device save with a stale version is refused');
is($stale_device->{'stale'}, 1, 'and marked stale');
like($stale_device->{'error'}, qr/device 'living_room_tv'/, 'naming the device');
is($stale_device->{'version'}, 2, 'and giving the current version');
is($stale_device->{'device'}{'room'}, 'den', 'with the current row');
is(JawnOS::Stage::Devices::stage_device_get('living_room_tv')->{'room'}, 'den',
	'and the refused save wrote nothing');

my $omitted_device = JawnOS::Stage::Devices::stage_device_save({
	name => 'living_room_tv', position => 5,
});
ok($omitted_device->{'ok'}, 'a device save with no version still saves');
is($omitted_device->{'device'}{'version'}, 3, 'and moves the version on');
is($omitted_device->{'device'}{'room'}, 'den', 'keeping the fields it does not name');
is($omitted_device->{'device'}{'position'}, 5, 'and writing the one it does');

# Two more devices: one with a simple default remote, one whose driver this
# slice does not implement.
JawnOS::Stage::Devices::stage_device_save({
	name => 'Den Lamp', room => 'Den', kind => 'lights', driver => 'ir',
	address => 'chip-2', capabilities => [ 'power' ], remote => 'Lamp Power',
});
JawnOS::Stage::Devices::stage_device_save({
	name => 'Kitchen Receiver', room => 'Kitchen', kind => 'receiver',
	driver => 'network', address => '192.0.2.5', capabilities => [ 'power' ],
});
is(scalar @{ JawnOS::Stage::Devices::stage_device_list() }, 3,
	'three devices are stored');

# ------------------------------------------------------------- the sound driver
my $speaker = JawnOS::Stage::Devices::stage_device_save({
	name => 'Kitchen Speaker', room => 'Kitchen', kind => 'Speaker', driver => 'Sound',
	address => 'alsa_output.kitchen', sound_kind => 'Output',
	capabilities => [ 'volume', 'mute', 'mode' ],
});
ok($speaker->{'ok'}, 'a device on the sound driver saves');
is($speaker->{'device'}{'kind'}, 'speaker', 'speaker is a known kind');
is($speaker->{'device'}{'driver'}, 'sound', 'sound is a known driver');
is($speaker->{'device'}{'sound_kind'}, 'output', 'sound_kind is normalized');
is($speaker->{'device'}{'address'}, 'alsa_output.kitchen',
	'the address is the Sound output id');
is(scalar @{ JawnOS::Stage::Devices::stage_device_list() }, 4,
	'four devices are stored');

# A heat pump is a device kind in its own right. Its brand and skin ride in the
# payload, and the handset map is keyed by the handset name.
my $heatpump = JawnOS::Stage::Devices::stage_device_save({
	name => 'Hall Heat Pump', room => 'Hall', kind => 'Heat-Pump', driver => 'ir',
	brand => 'Polaroid', skin => 'heatpump',
	capabilities => [ 'power', 'mode', 'temperature' ],
	remotes => { 'temp up' => 'Polaroid Temp Up', mode => 'Polaroid Mode' },
});
ok($heatpump->{'ok'}, 'a heat pump saves as a kind');
is($heatpump->{'device'}{'kind'}, 'heat-pump', 'the kind keeps its hyphen');
is($heatpump->{'device'}{'brand'}, 'Polaroid', 'the brand rides in the payload');
is($heatpump->{'device'}{'skin'}, 'heatpump', 'and so does the skin');
is($heatpump->{'device'}{'remotes'}{'temp_up'}, 'Polaroid Temp Up',
	'a spaced handset key is normalized to the stored key');
is(scalar @{ JawnOS::Stage::Devices::stage_device_list() }, 5,
	'five devices are stored');

# --------------------------------------------------------------- the IR send
my @sent;
{
	local *subs::remote_send = sub {
		my ($data) = @_;
		push @sent, { %{ $data } };
		return { ok => 1, sent => 1, pin => 4, name => $data->{'name'} };
	};

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'living_room_tv', set => { power => 'on' } },
		{ room => 'den' },
	);
	ok($result->{'ok'}, 'an IR step succeeds when the board sends it');
	is($result->{'applied'}, 1, 'it is applied');
	is($result->{'assumed'}, 1, 'and marked assumed, because IR is one-way');
	is($result->{'device'}, 'living_room_tv', 'the device is named');
	is($result->{'capability'}, 'power', 'the capability is named');
	is($result->{'value'}, 'on', 'the value is echoed');
	is($result->{'remote'}, 'TV Power', 'the learned remote is named');
	is(scalar @sent, 1, 'one remote is sent');
	is($sent[0]{'edt'}, 'microcontroller', 'the default board app is used');
	is($sent[0]{'chip_id'}, 'chip-1', 'the address is the board chip');
	is($sent[0]{'name'}, 'TV Power', 'the learned remote name is sent');
	like($result->{'speech'}, qr/assumed/, 'the speech says it is assumed');
}

# A watch is an emitter with an HTTP relay, not a board socket: its record's
# address is the LAN host and its port the relay (3000 when the record does not
# name one). A scene step must hand both to remote_send(), which then chooses
# the HTTP road, and it must key the remote store under the watch's own app.
{
	JawnOS::Stage::Devices::stage_device_save({
		name => 'Watch TV', kind => 'tv', driver => 'ir', host => 'T-Watch S3',
		address => '192.0.2.44', capabilities => [ 'power' ],
		remotes => { power => 'Watch Power' },
	});
	my @watch_sent;
	local *subs::remote_send = sub {
		my ($data) = @_;
		push @watch_sent, { %{ $data } };
		return { ok => 1, sent => 1, name => $data->{'name'} };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'watch_tv', set => { power => 'on' } },
		{},
	);
	ok($result->{'ok'}, 'a watch IR step succeeds when the relay answers');
	is(scalar @watch_sent, 1, 'one remote is sent');
	is($watch_sent[0]{'edt'}, 'watch', 'the watch app is used, not the board default');
	is($watch_sent[0]{'chip_id'}, '192.0.2.44', 'the address is the watch identity');
	is($watch_sent[0]{'address'}, '192.0.2.44', 'the LAN address rides as the target');
	is($watch_sent[0]{'port'}, '3000', 'and the relay port defaults to 3000');
	is($watch_sent[0]{'name'}, 'Watch Power', 'the learned remote name is sent');
}

{
	local *subs::remote_send = sub {
		return { ok => 1, sent => 1, name => $_[0]{'name'} };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'living_room_tv', set => { input => 'hdmi1' } },
		{},
	);
	ok($result->{'ok'}, 'an input step with a value succeeds');
	is($result->{'remote'}, 'HDMI 1', 'the capability and value pick the learned remote');
	is($result->{'capability'}, 'input', 'the capability is named');
	is($result->{'value'}, 'hdmi1', 'and the value');
}

{
	local *subs::remote_send = sub {
		return { ok => 1, sent => 1, name => $_[0]{'name'} };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'ir', device => 'den_lamp', set => { power => 'on' } },
		{},
	);
	ok($result->{'ok'}, 'a simple default remote is used when no map entry matches');
	is($result->{'remote'}, 'Lamp Power', 'the default remote name is sent');
	is($result->{'step_type'}, 'ir', 'the step type is carried');
}

# ------------------------------------------------------------- named failures
{
	my $called = 0;
	local *subs::remote_send = sub { $called++; return { ok => 1, sent => 1 }; };

	my $missing = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'no_such_device', set => { power => 'on' } }, {},
	);
	is($missing->{'ok'}, 0, 'a missing device fails');
	like($missing->{'error'}, qr/no device named 'no_such_device'/, 'and names it');

	my $undeclared = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'living_room_tv', set => { volume => '30' } }, {},
	);
	is($undeclared->{'ok'}, 0, 'an undeclared capability fails');
	like($undeclared->{'error'}, qr/does not declare capability 'volume'/, 'and names it');

	JawnOS::Stage::Devices::stage_device_save({
		name => 'Bare Amp', kind => 'amp', driver => 'ir', address => 'chip-3',
		capabilities => [ 'volume' ],
	});
	my $no_remote = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'bare_amp', set => { volume => '30' } }, {},
	);
	is($no_remote->{'ok'}, 0, 'a capability with no learned remote fails');
	like($no_remote->{'error'}, qr/no learned remote for capability 'volume'/, 'and says so');

	JawnOS::Stage::Devices::stage_device_save({
		name => 'No Chip TV', kind => 'tv', driver => 'ir',
		capabilities => [ 'power' ], remotes => { power => 'Power' },
	});
	my $no_chip = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'no_chip_tv', set => { power => 'on' } }, {},
	);
	is($no_chip->{'ok'}, 0, 'a device without a board chip fails');
	like($no_chip->{'error'}, qr/names no board chip/, 'and says why');

	my $unsupported = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'kitchen_receiver', set => { power => 'on' } }, {},
	);
	is($unsupported->{'ok'}, 0, 'a driver this slice does not implement is refused');
	ok($unsupported->{'unsupported'}, 'and marked unsupported');
	like($unsupported->{'error'}, qr/'network' driver is not implemented/, 'with the driver named');

	my $wrong_type = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'music', device => 'living_room_tv', set => { power => 'on' } }, {},
	);
	is($wrong_type->{'ok'}, 0, 'a step type the driver does not own is refused');
	ok($wrong_type->{'unsupported'}, 'and marked unsupported');
	like($wrong_type->{'error'}, qr/unsupported step type 'music'/, 'with the type named');

	is($called, 0, 'no refused step reaches the board');
}

{
	local *subs::remote_send = sub {
		return { ok => 1, sent => 0, name => $_[0]{'name'} };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'living_room_tv', set => { power => 'on' } }, {},
	);
	is($result->{'ok'}, 0, 'a send the board did not make is a failure');
	is($result->{'applied'}, 0, 'and applies nothing');
	like($result->{'error'}, qr/was not sent/, 'and names the remote');
}

# ------------------------------------------------------------------- page
{
	local *subs::ui = sub { return $_[0] };
	local *Manager::window_maker = sub {
		return { app => $_[0]{'app'}, contents => $_[0]{'contents'} };
	};
	my $c = FakeStageDevicesC->new({ timestamp => 123456, user_agent => 'test-agent' });
	Manager::action_53100($c);
	is($c->{'template'}, 'apps/stage', 'the page renders the stage template');
	my ($device) = grep { ($_->{'name'} // '') eq 'living_room_tv' }
		@{ $c->{'render'}{'devices'} || [] };
	ok($device, 'the page is handed the stored device');
	is($device->{'room'}, 'den', 'with its room');
	is($device->{'kind'}, 'tv', 'and its kind');
	is_deeply($device->{'capabilities'}, [ 'power', 'input' ], 'and its capabilities');
	is($c->{'json'}{'window'}{'app'}, 'stage', 'the page answers as a Stage window');
}

my $page = read_file("$root/templates/apps/stage.html.ep");
like($page, qr/&subs::ui\('Devices'\)/, 'the page has a Devices heading');
like($page, qr/&subs::ui\('No devices yet'\)/, 'and says No devices yet for an empty registry');
like($page, qr/stage_device_name/, 'it renders each device name');
like($page, qr/stage_device_capabilities/, 'and each device\'s capabilities');
like($page, qr/&subs::ui\('Scenes'\)/, 'it still lists the stored scenes');
like($page, qr/&subs::ui\('The first slice'\)/, 'and still says this is the first slice');
unlike($page, qr/<script\b/, 'no JavaScript rides the page');

# A page with no devices still gets an empty list.
{
	local *subs::ui = sub { return $_[0] };
	local *Manager::window_maker = sub { return { app => 'stage', contents => '' } };
	subs::setting_setter({
		app => 'stage', setting => 'stage_device', device => 'all', value => '[]',
	});
	subs::db_query('delete from stage_device');
	my $c = FakeStageDevicesC->new({ timestamp => 1, user_agent => 'test-agent' });
	Manager::action_53100($c);
	is_deeply($c->{'render'}{'devices'}, [], 'an empty registry gives the page no devices');
}

# ------------------------------------------------------------ routes/access
my %route;
foreach my $row ( @{ JawnOS::Routes->table } ) {
	$route{ lc($row->[1]) . ' ' . $row->[2] } = [ $row->[0], $row->[3], $row->[4] ];
}
for my $expect (
	[ 'get',  '/manager/stage/devices',        53104, 'action_53104' ],
	[ 'post', '/manager/stage/device',         53105, 'action_53105' ],
	[ 'post', '/manager/stage/device/command', 53106, 'action_53106' ],
	[ 'post', '/manager/stage/delete',         53107, 'action_53107' ],
) {
	my ($method, $path, $id, $action) = @$expect;
	my $row = $route{ $method . ' ' . $path };
	ok($row, "$method $path is registered");
	is($row ? $row->[0] : undef, $id, "as route $id");
	is($row ? $row->[1] : undef, $action, "with $action");
	is($row ? $row->[2] : undef, 'manager_stage', 'from the manager_stage module');
	is(subs::access_app_for_path($path), 'stage', 'and classified under the stage permission');
}

ok(defined &Manager::action_53104, 'the device list action is defined');
ok(defined &Manager::action_53105, 'the device save action is defined');
ok(defined &Manager::action_53106, 'the device command action is defined');
ok(defined &Manager::action_53107, 'the delete action is defined');

# ------------------------------------------------------- the new controllers
{
	my $c = FakeStageDevicesC->new();
	Manager::action_53104($c);
	is($c->{'json'}{'ok'}, 1, 'the device list answers ok');
	ok(ref $c->{'json'}{'devices'} eq 'ARRAY', 'with the devices');
}

{
	my $c = FakeStageDevicesC->new({
		device => '{"name":"Route Probe","room":"Hall","kind":"tv","driver":"ir",'
			. '"address":"chip-9","capabilities":["power"],'
			. '"remotes":{"power":"Route Power"}}',
	});
	Manager::action_53105($c);
	is($c->{'json'}{'ok'}, 1, 'the device save route saves');
	is($c->{'json'}{'device'}{'name'}, 'route_probe', 'and names the device');
	is($c->{'json'}{'device'}{'room'}, 'hall', 'and its room');

	my $bad = FakeStageDevicesC->new({ device => 'not json' });
	Manager::action_53105($bad);
	is($bad->{'json'}{'ok'}, 0, 'a device that is not an object is refused');
	like($bad->{'json'}{'error'}, qr/JSON object/, 'and says why');
}

{
	local *subs::remote_send = sub {
		return { ok => 1, sent => 1, name => $_[0]{'name'} };
	};
	my $c = FakeStageDevicesC->new({
		device => 'route_probe', room => 'hall', capability => 'power', value => 'on',
	});
	Manager::action_53106($c);
	is($c->{'json'}{'ok'}, 1, 'the command route sends one capability');
	is($c->{'json'}{'remote'}, 'Route Power', 'through the learned remote');
	is($c->{'json'}{'capability'}, 'power', 'and names the capability');

	my $missing = FakeStageDevicesC->new({ device => 'route_probe', room => 'hall' });
	Manager::action_53106($missing);
	is($missing->{'json'}{'ok'}, 0, 'a command with no capability is refused');
	like($missing->{'json'}{'error'}, qr/names no capability/, 'and says why');
}

# ------------------------------------------------------------------ delete
# A device has no seed, so the row is the identity. A row saved before the uuid
# column was written gets one at delete time, so the tombstone always names an
# uuid the merge (and a peer) can match. The second delete is idempotent.
my $delete_saved = JawnOS::Stage::Devices::stage_device_save({
	name => 'Delete Probe', room => 'Hall', kind => 'tv', driver => 'ir',
	address => 'chip-delete', capabilities => [ 'power' ],
	remotes => { power => 'Delete Power' },
});
ok($delete_saved->{'ok'}, 'a device to delete saves');
my $before_delete = scalar @{ JawnOS::Stage::Devices::stage_device_list() };

my $device_gone = JawnOS::Stage::Devices::stage_device_delete({ name => 'Delete Probe' });
ok($device_gone->{'ok'}, 'a device deletes by name');
is($device_gone->{'deleted'}, 1, 'removing the row');
is($device_gone->{'name'}, 'delete_probe', 'naming the device');
ok(length($device_gone->{'uuid'} // ''), 'and tombstoning a uuid');
ok(!JawnOS::Stage::Devices::stage_device_get('delete_probe'), 'so it is gone from the registry');
is(scalar @{ JawnOS::Stage::Devices::stage_device_list() }, $before_delete - 1,
	'and the list is one shorter');

my @device_tomb = @{ subs::db_query(
	q{select tbl, app, uuid, scope from sync_log where tbl = 'stage_device' and uuid = ?},
	$device_gone->{'uuid'} // '')->hashes };
is(scalar @device_tomb, 1, 'one durable tombstone was written');
is($device_tomb[0]{'tbl'}, 'stage_device', 'for the device table');
is($device_tomb[0]{'app'}, 'stage', 'under the stage app');
is($device_tomb[0]{'scope'}, 'single', 'with the single-row scope the merge honours');

my $device_again = JawnOS::Stage::Devices::stage_device_delete({ name => 'delete_probe' });
ok($device_again->{'ok'}, 'a second delete is not an error');
is($device_again->{'deleted'}, 0, 'it deletes nothing');
is($device_again->{'already'}, 1, 'and says the record was already gone');
is(scalar @{ subs::db_query(
	q{select 1 from sync_log where tbl = 'stage_device' and uuid = ?},
	$device_gone->{'uuid'} // '')->hashes }, 1, 'and writes no second tombstone');

# A caller-supplied uuid is the identity the delete names.
JawnOS::Stage::Devices::stage_device_save({
	name => 'Uuid Probe', kind => 'tv', driver => 'ir', uuid => 'uuid-probe-one',
	address => 'chip-u', capabilities => [ 'power' ], remotes => { power => 'Uuid Power' },
});
my $by_uuid = JawnOS::Stage::Devices::stage_device_delete({ uuid => 'uuid-probe-one' });
ok($by_uuid->{'ok'}, 'a device deletes by uuid');
is($by_uuid->{'deleted'}, 1, 'removing the row');
is($by_uuid->{'uuid'}, 'uuid-probe-one', 'and echoing the uuid');
ok(!JawnOS::Stage::Devices::stage_device_get('uuid_probe'), 'so it is gone from the registry');

# The route reaches the same delete path.
JawnOS::Stage::Devices::stage_device_save({
	name => 'Route Delete', kind => 'tv', driver => 'ir',
	address => 'chip-rd', capabilities => [ 'power' ], remotes => { power => 'Route Del' },
});
{
	my $c = FakeStageDevicesC->new({ kind => 'device', name => 'Route Delete' });
	Manager::action_53107($c);
	is($c->{'json'}{'ok'}, 1, 'the delete route deletes a device');
	is($c->{'json'}{'deleted'}, 1, 'reporting the row');
	ok(!JawnOS::Stage::Devices::stage_device_get('route_delete'), 'and the device is gone');

	my $missing = FakeStageDevicesC->new({ kind => 'device' });
	Manager::action_53107($missing);
	is($missing->{'json'}{'ok'}, 0, 'a delete that names nothing is refused');
	like($missing->{'json'}{'error'}, qr/names no record/, 'and says why');
}

done_testing();
