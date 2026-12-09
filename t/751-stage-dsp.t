# tests-for: lib/JawnOS/Stage/Dsp.pm lib/JawnOS/Stage/Driver.pm lib/JawnOS/Stage/Runner.pm lib/JawnOS/Stage/Devices.pm
# covers:    The compiled mode -> DSP plan: the neutral movie/music modes, the
#            `neutral => 1` live reset (the Stage-owned bands and dynamics back
#            to neutral), the action/dialogue/party tone and dynamics controls,
#            the EQ band map and its ±12 dB clamp, the night profile tightening
#            the limiter and maximizer, and the engine's real master-rack
#            name/range contract. The device `dsp` field (none default, engine
#            opt-in, invalid value refused), a `dsp => 'engine'` sound device
#            applying a mode's controls through Runner with a {mode}
#            substitution, a neutral scene clearing the live rack while the
#            remembered plan stays empty, the night overlay's drc reaching the
#            plan, an unavailable engine and an engine refusal reporting a skip
#            without claiming an applied DSP change, a device without `dsp`
#            staying record-only, and a policy-blocked scene never reaching the
#            driver. A `dsp => 'engine'` device also remembers a per-machine
#            pending plan on every mode step, reports `armed => 1` live or
#            unavailable, and a record-only device leaves the pending row
#            untouched.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use JawnOSTest;
use JawnOS::Stage::Dsp ();
use JawnOS::Stage::Devices ();
use JawnOS::Stage::Driver ();
use JawnOS::Stage::Store ();
use JawnOS::Stage::Runner ();
use JawnOS::Stage::Facts ();
use JawnOS::Audio::Engine ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer sound_kind_normalize sound_volume_valid
	db_query db_delete random_string_creator tombstone_writer
);

# A fixed identity keeps this file's run rows apart; the live probes are pinned
# to quiet defaults so the policy gate never blocks a step by accident.
local *subs::signatorial_designer = sub { return 'stage-dsp-test-machine' };
local *subs::silence_active = sub { return 0 };
local *subs::sound_house_level = sub { return 'sound' };
local *subs::clock_rings_read = sub { return {} };
local *Manager::padlock_global_locked = sub { return 0 };

{
	package FakeStageDspC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } } }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
}
package main;

# Start from an empty registry so a live snapshot cannot add a device.
subs::setting_setter({
	app => 'stage', setting => 'stage_device', device => 'all', value => '[]',
});
JawnOS::Stage::Devices::stage_device_list();
subs::db_query('delete from stage_device');

sub control_value {
	my ($plan, $name) = @_;
	for my $control ( @{ $plan->{'controls'} || [] } ) {
		return $control->{'value'} if ($control->{'name'} // '') eq $name;
	}
	return undef;
}

sub control_names {
	my ($plan) = @_;
	return [ map { $_->{'name'} } @{ $plan->{'controls'} || [] } ];
}

# --------------------------------------------------------------- neutral modes
for my $mode (qw(movie music)) {
	my $plan = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => $mode,
		values => { volume => 30 },
	});
	ok($plan->{'ok'}, "$mode builds a plan");
	is($plan->{'mode'}, $mode, "$mode is named");
	is_deeply($plan->{'controls'}, [], "$mode with no tone values is neutral");
}

# --------------------------------------------------------------- the live reset
{
my $neutral = JawnOS::Stage::Dsp::stage_mode_dsp({
	mode    => 'movie',
	values  => { volume => 30 },
	neutral => 1,
});
ok(@{ $neutral->{'controls'} }, 'a neutral mode resets the live rack');
is(control_value($neutral, 'master_eq.b125'), 0, 'the Stage-owned bass bands return to flat');
is(control_value($neutral, 'master_eq.b1k'), 0, 'and the centre bands');
is(control_value($neutral, 'master_comp.mix'), 0, 'the compressor returns to dry');
is(control_value($neutral, 'master_limiter.ceiling'), 0, 'the limiter opens');
is(control_value($neutral, 'master_maximizer.loudness'), 0, 'and the maximizer is neutral');

my $action = JawnOS::Stage::Dsp::stage_mode_dsp({
	mode    => 'action',
	values  => { bass => 2, drc => 'wide' },
	neutral => 1,
});
is(control_value($action, 'master_eq.b125'), 2, 'a tone the mode names is kept');
is(control_value($action, 'master_eq.b1k'), 0, 'a group it does not name is reset');
is(control_value($action, 'master_comp.thresh'), -18, 'and its dynamics are kept');
}

# --------------------------------------------------------------- action (wide)
{
	my $plan = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'action',
		values => { bass => 2, drc => 'wide', volume => 38 },
	});
	ok($plan->{'ok'}, 'action builds a plan');
	is(control_value($plan, 'master_eq.b125'), 2, 'bass 2 sets the 125 Hz fader');
	is(control_value($plan, 'master_eq.b250'), 2, 'bass 2 sets the 250 Hz fader');
	is(control_value($plan, 'master_eq.b1k'), undef, 'action does not touch the centre bands');
	is(control_value($plan, 'master_comp.thresh'), -18, 'wide uses the gentle compressor threshold');
	is(control_value($plan, 'master_comp.ratio'), 2, 'wide uses a low ratio');
	is(control_value($plan, 'master_limiter.ceiling'), 0, 'wide leaves the limiter ceiling open');
	is(control_value($plan, 'master_maximizer.loudness'), 0, 'wide adds no maximizer loudness');
	ok(@{ $plan->{'reasons'} }, 'the plan explains itself');
}

# ----------------------------------------------------------- dialogue (compressed)
{
	my $plan = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'dialogue',
		values => { center => 4, drc => 'compressed' },
	});
	is(control_value($plan, 'master_eq.b1k'), 4, 'centre 4 sets the 1 kHz fader');
	is(control_value($plan, 'master_eq.b2k'), 4, 'centre 4 sets the 2 kHz fader');
	is(control_value($plan, 'master_comp.thresh'), -24, 'compressed lowers the threshold');
	is(control_value($plan, 'master_comp.ratio'), 4, 'compressed raises the ratio');
	is(control_value($plan, 'master_limiter.ceiling'), -3, 'compressed tightens the limiter');
	is(control_value($plan, 'master_maximizer.loudness'), 0.35, 'compressed lifts loudness');
	is(control_value($plan, 'master_eq.b125'), undef, 'dialogue does not touch the bass bands');
}

# --------------------------------------------------------------- party (bass only)
{
	my $plan = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'party',
		values => { bass => 3 },
	});
	is_deeply(control_names($plan), [ 'master_eq.b125', 'master_eq.b250' ],
		'party with no drc changes only the bass bands');
}

# --------------------------------------------------------------- EQ clamps
{
	my $loud = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'party',
		values => { bass => 20 },
	});
	is(control_value($loud, 'master_eq.b125'), 12, 'a bass lift above +12 is clamped');
	is(control_value($loud, 'master_eq.b250'), 12, 'on both bass bands');

	my $quiet = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'dialogue',
		values => { center => -20 },
	});
	is(control_value($quiet, 'master_eq.b1k'), -12, 'a centre cut below -12 is clamped');
	is(control_value($quiet, 'master_eq.b2k'), -12, 'on both centre bands');

	my $bad = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'party',
		values => { bass => 'loud' },
	});
	is_deeply($bad->{'controls'}, [], 'a non-numeric tone value changes nothing');
	like(join(' ', @{ $bad->{'reasons'} }), qr/not a number/, 'and says why');
}

# --------------------------------------------------------------- night overrides
{
	my $night = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'night',
		values => { drc => 'compressed' },
	});
	my $compressed = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'dialogue',
		values => { drc => 'compressed' },
	});
	cmp_ok(control_value($night, 'master_limiter.ceiling'), '<',
		control_value($compressed, 'master_limiter.ceiling'),
		'night tightens the limiter ceiling below compressed');
	cmp_ok(control_value($night, 'master_maximizer.loudness'), '<',
		control_value($compressed, 'master_maximizer.loudness'),
		'night lowers the maximizer loudness below compressed');
	is(control_value($night, 'master_limiter.ceiling'), -9, 'the night ceiling is -9 dB');
	is(control_value($night, 'master_maximizer.loudness'), 0.2, 'the night loudness is 0.2');
}

# ------------------------------------------- every control is on the master rack
{
	my $plan = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'action',
		values => { bass => 2, center => 4, drc => 'wide' },
	});
	my %range = (
		'master_comp.thresh'        => [ -60, 0 ],
		'master_comp.attack'        => [ 1, 200 ],
		'master_comp.ratio'         => [ 1, 20 ],
		'master_comp.release'       => [ 50, 1000 ],
		'master_comp.mix'           => [ 0, 1 ],
		'master_limiter.ceiling'    => [ -24, 0 ],
		'master_limiter.release'    => [ 10, 500 ],
		'master_maximizer.ceiling'  => [ -24, 0 ],
		'master_maximizer.loudness' => [ 0, 1 ],
	);
	for my $control ( @{ $plan->{'controls'} } ) {
		my $name  = $control->{'name'};
		my $value = $control->{'value'};
		if ($name =~ /\Amaster_eq\.(b32|b64|b125|b250|b500|b1k|b2k|b4k|b8k|b16k)\z/) {
			cmp_ok($value, '>=', -12, "$name is at or above -12 dB");
			cmp_ok($value, '<=', 12, "$name is at or below +12 dB");
			next;
		}
		my $range = $range{$name};
		ok($range, "$name is a real master-rack control");
		next unless $range;
		cmp_ok($value, '>=', $range->[0], "$name is at or above its floor");
		cmp_ok($value, '<=', $range->[1], "$name is at or below its ceiling");
	}
}

# --------------------------------------------------------------- the dsp field
{
	my $engine = JawnOS::Stage::Devices::stage_device_save({
		name         => 'Engine Amp',
		room         => 'Den',
		kind         => 'amp',
		driver       => 'sound',
		address      => 'alsa_output.den',
		dsp          => 'engine',
		capabilities => [ 'mode' ],
	});
	ok($engine->{'ok'}, 'a sound device opts into the engine DSP');
	is($engine->{'device'}{'dsp'}, 'engine', 'the dsp field is engine');
	is(JawnOS::Stage::Devices::stage_device_get('engine_amp')->{'dsp'}, 'engine',
		'and survives the table payload');

	my $none = JawnOS::Stage::Devices::stage_device_save({
		name         => 'Record Only Amp',
		room         => 'Den',
		kind         => 'amp',
		driver       => 'sound',
		address      => 'alsa_output.record',
		capabilities => [ 'mode' ],
	});
	ok($none->{'ok'}, 'a sound device without dsp saves');
	is($none->{'device'}{'dsp'}, 'none', 'and defaults to none');

	my $bad = JawnOS::Stage::Devices::stage_device_save({
		name   => 'Bad Dsp Amp',
		room   => 'Den',
		kind   => 'amp',
		driver => 'sound',
		dsp    => 'receiver',
	});
	is($bad->{'ok'}, 0, 'a receiver dsp on a sound driver is refused');
	like($bad->{'error'}, qr/dsp receiver needs a network driver/, 'and says why');

	my $unknown = JawnOS::Stage::Devices::stage_device_save({
		name   => 'Unknown Dsp Amp',
		room   => 'Den',
		kind   => 'amp',
		driver => 'sound',
		dsp    => 'studio',
	});
	is($unknown->{'ok'}, 0, 'an unknown dsp value is refused');
	like($unknown->{'error'}, qr/unknown dsp 'studio'/, 'and names it');
}

# --------------------------------------------- a mode step through Runner applies
{
	JawnOS::Stage::Store::stage_scene_save({
		name  => 'dsp_action_probe',
		room  => 'den',
		mode  => 'movie',
		steps => [
			{ type => 'device', device => 'engine_amp', set => { mode => '{mode}' } },
		],
	});

	my @calls;
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 1 };
	local *JawnOS::Audio::Engine::audio_engine_param = sub {
		my ($track, $name, $value, $target) = @_;
		push @calls, [ $track, $name, $value, $target ];
		return { ok => 1 };
	};

	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageDspC->new(), 'dsp_action_probe', { requested => 'action' },
	);
	ok($run->{'ok'}, 'the action scene runs');
	is($run->{'mode'}{'mode'}, 'action', 'the requested action mode is effective');
	my $step = $run->{'steps'}[0];
	ok($step->{'ok'}, 'the device step succeeds');
	is($step->{'driver'}, 'sound', 'on the sound driver');
	is($step->{'dsp'}, 'engine', 'with the engine DSP');
	is($step->{'mode'}, 'action', 'the effective mode is carried');
	is($step->{'applied'}, 1, 'the DSP plan is applied');
	is($step->{'skipped'}, 0, 'and not skipped');
	ok(@{ $step->{'controls'} }, 'the controls are reported');
	is(control_value({ controls => $step->{'controls'} }, 'master_eq.b125'), 2,
		'the resolved bass reaches the EQ plan');
	is(control_value({ controls => $step->{'controls'} }, 'master_comp.thresh'), -18,
		'and the wide dynamics profile');
	like($step->{'speech'}, qr/through the JawnOS audio engine/, 'the speech names the engine');
	is($step->{'armed'}, 1, 'the mode is also armed for the next transport');

	my $pending = JawnOS::Stage::Dsp::stage_dsp_pending({});
	ok($pending, 'a pending plan is stored for this machine');
	is($pending->{'mode'}, 'action', 'with the effective mode');
	is(control_value({ controls => $pending->{'controls'} }, 'master_eq.b125'), 2,
		'and the same resolved tone');
	is(control_value({ controls => $pending->{'controls'} }, 'master_comp.thresh'), -18,
		'and the same dynamics');

	is(scalar @calls, scalar @{ $step->{'controls'} }, 'each control was sent once');
	is_deeply([ @{ $calls[0] } ], [ undef, 'master_eq.b125', 2, 'master' ],
		'the master rack is addressed with no track');
	for my $call ( @calls ) {
		is($call->[3], 'master', "$call->[1] is a master-rack write");
		ok(!defined $call->[0], "$call->[1] names no track");
	}
}

# ------------------------------------------- a neutral scene clears the live rack
{
	JawnOS::Stage::Store::stage_scene_save({
		name  => 'dsp_neutral_probe',
		room  => 'den',
		mode  => 'movie',
		steps => [
			{ type => 'device', device => 'engine_amp', set => { mode => '{mode}' } },
		],
	});

	my @calls;
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 1 };
	local *JawnOS::Audio::Engine::audio_engine_param = sub {
		my ($track, $name, $value, $target) = @_;
		push @calls, [ $name, $value ];
		return { ok => 1 };
	};

	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageDspC->new(), 'dsp_neutral_probe', {},
	);
	my $step = $run->{'steps'}[0];
	is($step->{'mode'}, 'movie', 'the neutral mode is carried');
	is($step->{'applied'}, 1, 'the neutral reset is applied');
	is($step->{'skipped'}, 0, 'and not skipped');
	like($step->{'speech'}, qr/cleared/, 'the speech says the mode was cleared');
	ok(scalar(grep { $_->[0] eq 'master_comp.mix' && $_->[1] == 0 } @calls),
		'the compressor was returned to dry');
	my $pending = JawnOS::Stage::Dsp::stage_dsp_pending({});
	ok($pending, 'the neutral plan is remembered');
	is_deeply($pending->{'controls'}, [],
		'but it is empty, so the next transport keeps its own master settings');
}

# ------------------------------------------- the night overlay's drc wins
{
	my @calls;
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 1 };
	local *JawnOS::Audio::Engine::audio_engine_param = sub {
		my ($track, $name, $value, $target) = @_;
		push @calls, [ $track, $name, $value, $target ];
		return { ok => 1 };
	};

	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageDspC->new(), 'dsp_action_probe',
		{ requested => 'action', late_night => 1 },
	);
	my $step = $run->{'steps'}[0];
	is($step->{'mode'}, 'action', 'the content mode is still action');
	is($step->{'applied'}, 1, 'the night overlay still applies a plan');
	is(control_value({ controls => $step->{'controls'} }, 'master_comp.thresh'), -24,
		'the night compressed drc replaces action wide');
	is(control_value({ controls => $step->{'controls'} }, 'master_limiter.ceiling'), -3,
		'and tightens the limiter');
}

# --------------------------------------------- an unavailable engine is a skip
{
	my $called = 0;
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 0 };
	local *JawnOS::Audio::Engine::audio_engine_param = sub { $called++; return { ok => 1 } };

	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageDspC->new(), 'dsp_action_probe', { requested => 'action' },
	);
	ok($run->{'ok'}, 'an unavailable engine does not fail the scene');
	my $step = $run->{'steps'}[0];
	ok($step->{'ok'}, 'the step is understood');
	is($step->{'applied'}, 0, 'but applies nothing');
	is($step->{'skipped'}, 1, 'it is skipped');
	is($called, 0, 'and no control was sent');
	is($step->{'armed'}, 1, 'but the mode is armed for the next playback');
	like($step->{'speech'}, qr/not running/, 'the speech says the engine is not running');
	like($step->{'speech'}, qr/armed for the next playback/, 'and that the mode is armed');
	ok(@{ $step->{'controls'} }, 'the plan that was not applied is carried');
	my $pending = JawnOS::Stage::Dsp::stage_dsp_pending({});
	ok($pending, 'the pending plan survives an absent engine');
	is($pending->{'mode'}, 'action', 'with the mode');
}

# --------------------------------------------- an engine refusal is honest
{
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 1 };
	local *JawnOS::Audio::Engine::audio_engine_param = sub {
		return { ok => 0, error => 'no audio session is running' };
	};

	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageDspC->new(), 'dsp_action_probe', { requested => 'action' },
	);
	my $step = $run->{'steps'}[0];
	ok($step->{'ok'}, 'a refusal does not fail the scene');
	is($step->{'applied'}, 0, 'no DSP change is claimed');
	is($step->{'skipped'}, 1, 'the step is skipped');
	is($step->{'armed'}, 1, 'and armed for the next playback');
	is($step->{'error'}, 'no audio session is running', 'the engine reason is named');
	ok(!@{ $step->{'controls_applied'} || [] }, 'and no control is claimed applied');
	like($step->{'speech'}, qr/armed for the next playback/, 'the speech says the mode is armed');
}

# --------------------------------------------- a device without dsp is record-only
{
	JawnOS::Stage::Store::stage_scene_save({
		name  => 'dsp_record_probe',
		room  => 'den',
		mode  => 'movie',
		steps => [
			{ type => 'device', device => 'record_only_amp', set => { mode => '{mode}' } },
		],
	});

	my $called = 0;
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 1 };
	local *JawnOS::Audio::Engine::audio_engine_param = sub { $called++; return { ok => 1 } };

	# A sentinel plan: a record-only device must leave it untouched.
	my $sentinel = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'night',
		values => { drc => 'night' },
	});
	ok(JawnOS::Stage::Dsp::stage_dsp_remember($sentinel, {})->{'ok'},
		'a sentinel plan is stored for this machine');

	my $run = JawnOS::Stage::Runner::stage_run_scene(
		FakeStageDspC->new(), 'dsp_record_probe', { requested => 'action' },
	);
	my $step = $run->{'steps'}[0];
	ok($step->{'ok'}, 'the record-only mode step succeeds');
	is($step->{'applied'}, 0, 'and applies nothing');
	is($step->{'skipped'}, 1, 'it is skipped');
	is($called, 0, 'the engine is never addressed');
	like($step->{'speech'}, qr/no DSP mapping exists yet/, 'and says the mode is recorded only');
	ok(!exists $step->{'armed'}, 'a record-only device reports no arming');
	my $pending = JawnOS::Stage::Dsp::stage_dsp_pending({});
	is($pending->{'mode'}, 'night', 'a record-only device writes no plan');
}

# --------------------------------------------- policy blocks never reach the driver
{
	my $driver_calls = 0;
	local *JawnOS::Stage::Driver::stage_apply_step = sub {
		$driver_calls++;
		return { ok => 1, applied => 1, skipped => 0 };
	};
	my $engine_calls = 0;
	local *JawnOS::Audio::Engine::audio_engine_available = sub { return 1 };
	local *JawnOS::Audio::Engine::audio_engine_param = sub { $engine_calls++; return { ok => 1 } };

	{
		local *subs::silence_active = sub { return 1 };
		my $blocked = JawnOS::Stage::Runner::stage_run_scene(
			FakeStageDspC->new(), 'dsp_action_probe', { requested => 'action' },
		);
		my $step = $blocked->{'steps'}[0];
		is($driver_calls, 0, 'a blocked scene never calls the driver');
		is($engine_calls, 0, 'and never reaches the engine');
		is($step->{'skipped'}, 1, 'the device step is skipped');
		ok($step->{'blocked'}, 'with the blocked fact carried');
	}

	{
		my $deferred = JawnOS::Stage::Runner::stage_run_scene(
			FakeStageDspC->new(), 'dsp_action_probe', { requested => 'action', call_active => 1 },
		);
		is($driver_calls, 0, 'a deferred scene never calls the driver');
		is($engine_calls, 0, 'and never reaches the engine');
		ok($deferred->{'steps'}[0]{'deferred'}, 'the deferral is carried');
	}
}

done_testing();
