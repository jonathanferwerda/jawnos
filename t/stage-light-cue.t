#!/usr/bin/perl
# tests-for: lib/JawnOS/Stage/Driver.pm lib/JawnOS/Stage/Runner.pm
# covers:    The PWM light cue layer: a `pwm` device (or a light device
#            declaring the `pwm` capability) takes a level 0..100 (bare or with
#            %) and sends it as the numeric state through the embedded board
#            toggle path, reporting applied + assumed; an out-of-range or
#            unreadable level is refused. A scene `light` step runs through the
#            Runner cue layer and reaches the board; a level 0 blackout needs
#            the scene's home safety and is blocked for a guest scene.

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

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer
);

local *subs::signatorial_designer = sub { return 'stage-light-cue-machine' };
local *subs::silence_active = sub { return 0 };
local *subs::sound_house_level = sub { return 'sound' };
local *subs::clock_rings_read = sub { return {} };
local *Manager::padlock_global_locked = sub { return 0 };

{
	package FakeStageLightC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } } }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
}
package main;

subs::setting_setter({
	app => 'stage', setting => 'stage_device', device => 'all', value => '[]',
});
subs::setting_setter({
	app => 'stage', setting => 'stage_mode', device => 'all', value => '[]',
});

my @calls;
local *subs::embedded_toggle = sub {
	my ($data) = @_;
	push @calls, { %{ $data } };
	return { state => $data->{'state'}, formatted_state => $data->{'state'} };
};

my $dimmer = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Stage Dimmer',
	room         => 'Stage',
	kind         => 'lights',
	driver       => 'pwm',
	chip_id      => 'chip-9',
	pin          => 8,
	capabilities => ['pwm'],
});
ok($dimmer->{'ok'}, 'a pwm dimmer device saves');
is($dimmer->{'device'}{'driver'}, 'pwm', 'on the pwm driver');

my $lamp = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Stage Lamp',
	room         => 'Stage',
	kind         => 'lights',
	driver       => 'light',
	chip_id      => 'chip-2',
	pin          => 6,
	capabilities => [ 'power', 'pwm' ],
});
ok($lamp->{'ok'}, 'a light device declaring pwm saves');

# -------------------------------------------------------- the driver level
{
	@calls = ();
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'stage_dimmer', set => { pwm => 40 } },
		{},
	);
	ok($result->{'ok'}, 'a pwm step is ok');
	is($result->{'driver'}, 'pwm', 'on the pwm driver');
	is($result->{'applied'}, 1, 'and applied');
	is($result->{'assumed'}, 1, 'as a one-way board send, assumed');
	is($result->{'pwm'}, 40, 'naming the level');
	is($result->{'capability'}, 'pwm', 'the capability is pwm');
	is($result->{'component'}, 'led', 'on the led component by default');
	is($result->{'pin'}, 8, 'on the board pin');
	is($result->{'state'}, '40', 'the board reply is the state');
	like($result->{'speech'} // '', qr/to 40% on pin 8/, 'the speech names the level and pin');
	is($calls[0]{'state'}, 40, 'the board received the numeric level');
	is($calls[0]{'component'}, 'led', 'as an led send');
	is($calls[0]{'pin'}, 8, 'on the named pin');
	is($calls[0]{'chip_id'}, 'chip-9', 'and the named chip');

	@calls = ();
	my $percent = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'light', device => 'stage_lamp', set => { pwm => '75%' } },
		{},
	);
	ok($percent->{'ok'}, 'a light step with a percent value is ok');
	is($percent->{'pwm'}, 75, 'parsing 75% as 75');
	is($percent->{'assumed'}, 1, 'and assumed');
	is($calls[0]{'state'}, 75, 'sent as the numeric level');

	my $too_high = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'stage_dimmer', set => { pwm => 101 } },
		{},
	);
	ok(!$too_high->{'ok'}, 'a level above 100 is refused');
	like($too_high->{'error'} // '', qr/use 0 to 100/, 'naming the range');

	my $word = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'stage_dimmer', set => { pwm => 'bright' } },
		{},
	);
	ok(!$word->{'ok'}, 'a non-numeric level is refused');
	like($word->{'error'} // '', qr/PWM level/, 'naming the PWM level');
}

# ------------------------------------------------------------ the cue layer
JawnOS::Stage::Store::stage_scene_save({
	name   => 'dim_cue',
	kind   => 'show',
	room   => 'stage',
	safety => 'home',
	steps  => [
		{ type => 'light', device => 'stage_dimmer', set => { pwm => 35 } },
		{ type => 'light', device => 'stage_lamp', set => { pwm => 0 } },
	],
});
{
	@calls = ();
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageLightC->new(), 'dim_cue', {});
	ok($run->{'ok'}, 'a scene with light steps runs');
	my $first = $run->{'steps'}[0];
	ok($first->{'ok'}, 'the first light step runs');
	is($first->{'step_type'}, 'light', 'as a light step');
	is($first->{'pwm'}, 35, 'setting 35');
	is($first->{'assumed'}, 1, 'assumed');
	is($calls[0]{'state'}, 35, 'the board received 35');
	my $second = $run->{'steps'}[1];
	ok($second->{'ok'}, 'the blackout light step runs at home safety');
	is($second->{'pwm'}, 0, 'at level 0');
	is($calls[1]{'state'}, 0, 'sent to the board as 0');
}

JawnOS::Stage::Store::stage_scene_save({
	name   => 'guest_dim',
	kind   => 'show',
	room   => 'stage',
	safety => 'guest',
	steps  => [ { type => 'light', device => 'stage_dimmer', set => { pwm => 0 } } ],
});
{
	@calls = ();
	my $run = JawnOS::Stage::Runner::stage_run_scene(FakeStageLightC->new(), 'guest_dim', {});
	my $step = $run->{'steps'}[0];
	ok($step->{'safety_blocked'}, 'a guest scene cannot black out the lights');
	ok(!$step->{'ok'}, 'and the step is blocked');
	is(scalar @calls, 0, 'nothing reached the board');
}

done_testing();
