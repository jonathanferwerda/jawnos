# tests-for: lib/JawnOS/Stage/Driver.pm lib/JawnOS/Stage/Runner.pm lib/JawnOS/Stage/Devices.pm
# covers:    The first receiver/engine driver: a sound device's volume and mute
#            applied through the Sound app's own writers (subs::sound_set /
#            subs::sound_mute), the output/input sound_kind, a mode recorded but
#            skipped because no DSP mapping exists yet, and the named failures
#            (missing device, undeclared capability, missing address, Sound's own
#            error, unsupported power/input). A scene device step through Runner
#            proves {volume} is resolved before the driver sees it. The IR tests
#            in t/744 stay green.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use JawnOSTest;
use JawnOS::Stage::Devices ();
use JawnOS::Stage::Driver ();
use JawnOS::Stage::Store ();
use JawnOS::Stage::Runner ();
use JawnOS::Stage::Facts ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer sound_kind_normalize sound_volume_valid
);

# A fixed identity keeps this file's run rows apart; the live probes are pinned
# to quiet defaults so the policy gate never blocks the device step.
local *subs::signatorial_designer = sub { return 'stage-engine-test-machine' };
local *subs::silence_active = sub { return 0 };
local *subs::sound_house_level = sub { return 'sound' };
local *subs::clock_rings_read = sub { return {} };
local *Manager::padlock_global_locked = sub { return 0 };

{
	package FakeStageEngineC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } } }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
}
package main;

# Start from an empty registry and the compiled mode table so no live snapshot
# changes the resolved volume.
subs::setting_setter({
	app => 'stage', setting => 'stage_device', device => 'all', value => '[]',
});
subs::setting_setter({
	app => 'stage', setting => 'stage_mode', device => 'all', value => '[]',
});

my $amp = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Living Room Amp',
	room         => 'Living Room',
	kind         => 'amp',
	driver       => 'sound',
	host         => 'server',
	address      => 'alsa_output.living_room',
	sound_kind   => 'output',
	capabilities => [ 'volume', 'mute', 'mode', 'power', 'input' ],
});
ok($amp->{'ok'}, 'a sound amp saves');
is($amp->{'device'}{'driver'}, 'sound', 'on the sound driver');
is($amp->{'device'}{'sound_kind'}, 'output', 'with an output sound_kind');

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Kitchen Speaker',
	room         => 'Kitchen',
	kind         => 'speaker',
	driver       => 'sound',
	address      => 'alsa_input.kitchen',
	sound_kind   => 'input',
	capabilities => [ 'volume' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name         => 'Bare Sound',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'sound',
	capabilities => [ 'volume' ],
});

# ------------------------------------------------------- volume through Sound
{
	my @call;
	local *subs::sound_set = sub {
		push @call, [ @_ ];
		return { ok => 1, changed => { volume => 37 } };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'living_room_amp', set => { volume => '37' } },
		{},
	);
	ok($result->{'ok'}, 'a volume step succeeds when Sound sets it');
	is($result->{'driver'}, 'sound', 'on the sound driver');
	is($result->{'applied'}, 1, 'and is applied');
	is($result->{'assumed'}, 0, 'as a two-way write, not assumed');
	is($result->{'skipped'}, 0, 'and not skipped');
	is($result->{'device'}, 'living_room_amp', 'the device is named');
	is($result->{'capability'}, 'volume', 'the capability is named');
	is($result->{'value'}, '37', 'the value is echoed');
	is($result->{'sound_kind'}, 'output', 'the output side is named');
	is($result->{'address'}, 'alsa_output.living_room', 'and the Sound output id');
	is_deeply($call[0], [ 'output', 'alsa_output.living_room', '37' ],
		'Sound received the kind, the output id and the volume');
	like($result->{'speech'}, qr/through Sound/, 'the speech says Sound applied it');
}

# -------------------------------------------------------- output/input kinds
{
	my @call;
	local *subs::sound_set = sub {
		push @call, [ @_ ];
		return { ok => 1 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'kitchen_speaker', set => { volume => '55' } },
		{},
	);
	ok($result->{'ok'}, 'an input device sets its own volume');
	is($result->{'sound_kind'}, 'input', 'with the input sound_kind');
	is_deeply($call[0], [ 'input', 'alsa_input.kitchen', '55' ],
		'Sound received the input side');
}

# --------------------------------------------------------- mute through Sound
{
	my @call;
	local *subs::sound_mute = sub {
		push @call, [ @_ ];
		return { ok => 1, changed => { muted => 1 } };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'living_room_amp', set => { mute => 'on' } },
		{},
	);
	ok($result->{'ok'}, 'a mute step succeeds when Sound sets it');
	is($result->{'driver'}, 'sound', 'on the sound driver');
	is($result->{'applied'}, 1, 'and is applied');
	is($result->{'assumed'}, 0, 'not assumed');
	is($result->{'capability'}, 'mute', 'the capability is mute');
	is($result->{'value'}, 'on', 'with the requested value');
	is_deeply($call[0], [ 'output', 'alsa_output.living_room', 'on' ],
		'Sound received the mute write');
	like($result->{'speech'}, qr/mute on through Sound/, 'the speech names the mute');
}

# ------------------------------------------------------------- mode recorded
{
	my $called = 0;
	local *subs::sound_set  = sub { $called++; return { ok => 1 } };
	local *subs::sound_mute = sub { $called++; return { ok => 1 } };
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'living_room_amp', set => { mode => 'movie' } },
		{},
	);
	is($called, 0, 'a mode step does not reach a Sound writer');
	ok($result->{'ok'}, 'a mode step is recorded as a resolved answer');
	is($result->{'driver'}, 'sound', 'on the sound driver');
	is($result->{'applied'}, 0, 'but nothing is applied');
	is($result->{'skipped'}, 1, 'it is skipped');
	is($result->{'capability'}, 'mode', 'the mode capability is named');
	is($result->{'value'}, 'movie', 'with the mode value');
	like($result->{'speech'}, qr/no DSP mapping exists yet/, 'and says no DSP mapping exists');
}

# ------------------------------------------------------------- named failures
{
	my $called = 0;
	local *subs::sound_set  = sub { $called++; return { ok => 1 } };
	local *subs::sound_mute = sub { $called++; return { ok => 1 } };

	my $missing = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'no_such_device', set => { volume => '20' } }, {},
	);
	is($missing->{'ok'}, 0, 'a missing device fails');
	like($missing->{'error'}, qr/no device named 'no_such_device'/, 'and names it');

	my $undeclared = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'kitchen_speaker', set => { mute => 'on' } }, {},
	);
	is($undeclared->{'ok'}, 0, 'an undeclared capability fails');
	like($undeclared->{'error'}, qr/does not declare capability 'mute'/, 'and names it');

	my $no_address = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'bare_sound', set => { volume => '20' } }, {},
	);
	is($no_address->{'ok'}, 0, 'a sound device without an address fails');
	like($no_address->{'error'}, qr/names no address for the sound driver/, 'and says why');

	my $power = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'living_room_amp', set => { power => 'on' } }, {},
	);
	is($power->{'ok'}, 0, 'power is not implemented by the sound driver');
	ok($power->{'unsupported'}, 'and is marked unsupported');
	like($power->{'error'}, qr/does not implement capability 'power'/, 'with the capability named');

	my $input = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'living_room_amp', set => { input => 'hdmi1' } }, {},
	);
	is($input->{'ok'}, 0, 'input is not implemented by the sound driver');
	ok($input->{'unsupported'}, 'and is marked unsupported');
	like($input->{'error'}, qr/does not implement capability 'input'/, 'with the capability named');

	is($called, 0, 'no refused step reaches a Sound writer');
}

# -------------------------------------------------- Sound's own error is named
{
	local *subs::sound_set = sub { return { ok => 0, error => 'no sound backend' } };
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'living_room_amp', set => { volume => '30' } }, {},
	);
	is($result->{'ok'}, 0, 'a Sound refusal fails the step');
	is($result->{'driver'}, 'sound', 'on the sound driver');
	is($result->{'applied'}, 0, 'and applies nothing');
	is($result->{'error'}, 'no sound backend', 'with the Sound error named');
}

{
	local *subs::sound_set = sub { die "the mixer is wedged\n" };
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'living_room_amp', set => { volume => '30' } }, {},
	);
	is($result->{'ok'}, 0, 'a Sound writer that dies fails the step');
	like($result->{'error'}, qr/the Sound app failed: the mixer is wedged/,
		'and names the failure');
}

# ------------------------------------- the resolved volume reaches the driver
{
	JawnOS::Stage::Store::stage_scene_save({
		name  => 'engine_probe',
		room  => 'den',
		mode  => 'movie',
		steps => [
			{
				type   => 'device',
				device => 'living_room_amp',
				set    => { volume => '{volume}' },
			},
		],
	});

	my @call;
	local *subs::sound_set = sub {
		push @call, [ @_ ];
		return { ok => 1 };
	};
	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageEngineC->new(), 'engine_probe', {},
	);
	ok($run->{'ok'}, 'the engine scene runs');
	is($run->{'mode'}{'volume'}, 30, 'the movie mode resolves to 30');
	is($run->{'resolved'}{'steps'}[0]{'set'}{'volume'}, 30,
		'the recorded step carries the resolved volume');
	my $step = $run->{'steps'}[0];
	ok($step->{'ok'}, 'the device step runs through the runner');
	is($step->{'driver'}, 'sound', 'on the sound driver');
	is($step->{'applied'}, 1, 'and is applied');
	is($step->{'assumed'}, 0, 'without being assumed');
	is($step->{'device'}, 'living_room_amp', 'the device is named');
	is($step->{'capability'}, 'volume', 'the capability is volume');
	is($step->{'value'}, 30, 'with the resolved value');
	is_deeply($call[0], [ 'output', 'alsa_output.living_room', '30' ],
		'Sound received the volume Runner resolved');
}

done_testing();
