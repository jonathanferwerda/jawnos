# tests-for: lib/JawnOS/Stage/Driver.pm lib/JawnOS/Stage/Devices.pm
# covers:    The pin/relay/light driver behind the closed contract: a device
#            names the board chip, a 0..29 pin and the component it switches
#            (relay by default, led for a light), and a step says on/off or
#            toggle. The embedded send is localized so no board is touched;
#            the driver records applied + assumed, the physical state, the pin
#            and the component. Covers the named failures (missing pin, missing
#            chip, unknown component, an undeclared capability, an unreadable
#            value) and the save-time validation of `pin` and `component`.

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

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer db_query db_delete random_string_creator tombstone_writer
);

JawnOS::Stage::Devices::stage_device_list();   # ensure the table
subs::db_query('delete from stage_device');

my @calls;
local *subs::embedded_toggle = sub {
	my ($data) = @_;
	push @calls, { %{ $data } };
	return { state => ($data->{'state'} eq 'on' ? 1 : 0), formatted_state => $data->{'state'} };
};

my $relay = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Stage Relay',
	room         => 'Den',
	kind         => 'relay',
	driver       => 'relay',
	chip_id      => 'chip-1',
	pin          => 5,
	capabilities => ['power'],
});
ok($relay->{'ok'}, 'a relay device saves');
is($relay->{'device'}{'pin'}, 5, 'the pin is stored as a number');

my $light = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Stage Lamp',
	room         => 'Den',
	kind         => 'lights',
	driver       => 'light',
	address      => 'chip-2',
	pin          => 6,
	capabilities => ['power'],
});
ok($light->{'ok'}, 'a light device saves');

my $toggle = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Stage Toggle',
	room         => 'Den',
	kind         => 'relay',
	driver       => 'pin',
	chip_id      => 'chip-1',
	pin          => 7,
	capabilities => ['power'],
	state        => { formatted_state => 'on' },
});
ok($toggle->{'ok'}, 'a toggle device saves with its last state');

my $bad_pin = JawnOS::Stage::Devices::stage_device_save({
	name => 'Bad Pin', kind => 'relay', driver => 'relay', chip_id => 'chip-1',
	pin => 30, capabilities => ['power'],
});
is($bad_pin->{'ok'}, 0, 'a pin above 29 is refused');
like($bad_pin->{'error'}, qr/0 to 29/, 'and names the range');

my $bad_component = JawnOS::Stage::Devices::stage_device_save({
	name => 'Bad Component', kind => 'relay', driver => 'relay', chip_id => 'chip-1',
	pin => 5, component => 'button', capabilities => ['power'],
});
is($bad_component->{'ok'}, 0, 'an input component is refused');
like($bad_component->{'error'}, qr/unknown component 'button'/, 'and names it');

# ---------------------------------------------------------------- the relay
{
	@calls = ();
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'pin', device => 'stage_relay', set => { power => 'on' } }, {},
	);
	ok($result->{'ok'}, 'the relay step succeeds');
	is($result->{'applied'}, 1, 'one output was sent');
	is($result->{'assumed'}, 1, 'the asynchronous board send is assumed');
	is($result->{'driver'}, 'relay', 'the relay driver is named');
	is($result->{'pin'}, '5', 'the pin is carried');
	is($result->{'component'}, 'relay', 'the component is carried');
	is($result->{'state'}, 'on', 'the intended state is carried');
	is(scalar @calls, 1, 'the board was called once');
	is($calls[0]{'app'}, 'stage', 'the Stage toggle ledger is used');
	is($calls[0]{'pin'}, '5', 'the pin reaches the board');
	is($calls[0]{'chip_id'}, 'chip-1', 'the chip reaches the board');
	is($calls[0]{'edt'}, 'microcontroller', 'the default edt is used');
	is($calls[0]{'component'}, 'relay', 'the component reaches the board');
	is($calls[0]{'state'}, 'on', 'the physical state reaches the board');

	@calls = ();
	my $off = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'pin', device => 'stage_relay', set => { power => 'off' } }, {},
	);
	is($off->{'state'}, 'off', 'off is a state, not a toggle');
	is($calls[0]{'state'}, 'off', 'and it reaches the board');
}

# ----------------------------------------------------------------- the light
{
	@calls = ();
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'pin', device => 'stage_lamp', set => { power => 'on' } }, {},
	);
	ok($result->{'ok'}, 'the light step succeeds');
	is($result->{'driver'}, 'light', 'the light driver is named');
	is($result->{'component'}, 'led', 'a light defaults to the board LED');
	is($calls[0]{'chip_id'}, 'chip-2', 'the address is the chip fallback');
	is($calls[0]{'component'}, 'led', 'and the component reaches the board');
}

# ---------------------------------------------------------------- the toggle
{
	@calls = ();
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'pin', device => 'stage_toggle', set => { power => 'toggle' } }, {},
	);
	is($result->{'state'}, 'off', 'toggle inverts the last on state');
	is($calls[0]{'state'}, 'off', 'and the inverted state reaches the board');
}

# ------------------------------------------------------------ named failures
{
	my $missing = JawnOS::Stage::Devices::stage_device_save({
		name => 'No Pin', kind => 'relay', driver => 'relay', chip_id => 'chip-1',
		capabilities => ['power'],
	});
	ok($missing->{'ok'}, 'a relay without a pin still saves (the step refuses it)');
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'pin', device => 'no_pin', set => { power => 'on' } }, {},
	);
	ok(!$result->{'ok'}, 'a step on a device without a pin fails');
	like($result->{'error'}, qr/names no board pin/, 'and names the pin');

	my $no_chip = JawnOS::Stage::Devices::stage_device_save({
		name => 'No Chip', kind => 'relay', driver => 'relay', pin => 8,
		capabilities => ['power'],
	});
	ok($no_chip->{'ok'}, 'a relay without a chip still saves');
	$result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'pin', device => 'no_chip', set => { power => 'on' } }, {},
	);
	ok(!$result->{'ok'}, 'a step on a device without a chip fails');
	like($result->{'error'}, qr/names no board chip/, 'and names the chip');

	$result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'pin', device => 'stage_relay', set => { volume => 'on' } }, {},
	);
	ok(!$result->{'ok'}, 'an undeclared capability is refused');
	like($result->{'error'}, qr/does not declare capability 'volume'/, 'and names it');

	$result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'pin', device => 'stage_relay', set => { power => 'dim' } }, {},
	);
	ok(!$result->{'ok'}, 'an unreadable output value is refused');
	like($result->{'error'}, qr/use on, off or toggle/, 'and says what to use');
}

done_testing();
