# tests-for: lib/JawnOS/Stage/Driver.pm
# covers:    The Denon/Marantz vendor network adapter behind the closed contract:
#            a network device whose `protocol` is `denon` or `marantz`
#            (case-insensitive) dispatches to the Denon HTTP IP control adapter.
#            Covers power, zone and port, the input map and an unmapped input,
#            mute, the dB volume mapping and its range, the sound mode, an
#            explicit status read, the readback that confirms a write, a
#            disagreeing or failed readback, malformed status, missing address,
#            invalid zone, undeclared and unsupported capabilities, a write
#            refusal, and the generic HTTP command map still dispatched for
#            protocol http. The outbound request helper is localized so no test
#            touches a real network.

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
	sound_kind_normalize sound_volume_valid db_query
);

subs::setting_setter({
	app => 'stage', setting => 'stage_device', device => 'all', value => '[]',
});
JawnOS::Stage::Devices::stage_device_list();
subs::db_query('delete from stage_device');

sub denon_xml {
	my (%given) = @_;
	my $power = defined $given{'power'} ? $given{'power'} : 'ON';
	my $input = defined $given{'input'} ? $given{'input'} : 'HDMI1';
	my $mode  = defined $given{'mode'}  ? $given{'mode'}  : 'MOVIE';
	my $mute  = defined $given{'mute'}  ? $given{'mute'}  : 'false';
	my $val   = defined $given{'vol'}   ? $given{'vol'}   : '-40.0';
	return '<item><MainZone>'
		. "<Power><value>$power</value></Power>"
		. "<InputFuncSelect><value>$input</value></InputFuncSelect>"
		. "<SoundMode><value>$mode</value></SoundMode>"
		. "<MasterVolume><value>$val</value></MasterVolume>"
		. "<Mute><value>$mute</value></Mute>"
		. '</MainZone></item>';
}

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Denon Receiver',
	room         => 'Living Room',
	kind         => 'receiver',
	driver       => 'network',
	host         => 'server',
	protocol     => 'Denon',       # case-insensitive
	address      => 'denon.test',
	capabilities => [ 'power', 'input', 'mute', 'volume', 'status', 'mode' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name         => 'Denon Den',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'denon',
	address      => 'denon.test',
	port         => 9000,
	zone         => 'Zone2',
	capabilities => [ 'power' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name         => 'Denon Input Map',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'denon',
	address      => 'denon.test',
	capabilities => [ 'input' ],
	input_map    => { hdmi1 => 'HDMI3' },
});
JawnOS::Stage::Devices::stage_device_save({
	name           => 'Denon Quiet Range',
	room           => 'Den',
	kind           => 'receiver',
	driver         => 'network',
	protocol       => 'denon',
	address        => 'denon.test',
	capabilities   => [ 'volume' ],
	volume_db_min  => -60,
	volume_db_max  => 0,
});
JawnOS::Stage::Devices::stage_device_save({
	name           => 'Denon Unsafe Range',
	room           => 'Den',
	kind           => 'receiver',
	driver         => 'network',
	protocol       => 'denon',
	address        => 'denon.test',
	capabilities   => [ 'volume' ],
	volume_db_min  => -80,
	volume_db_max  => 25,
});
JawnOS::Stage::Devices::stage_device_save({
	name         => 'Denon No Address',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'denon',
	capabilities => [ 'power' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name         => 'Denon Bad Zone',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'denon',
	address      => 'denon.test',
	zone         => 'Main Zone',
	capabilities => [ 'power' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name         => 'Denon Tuner',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'denon',
	address      => 'denon.test',
	capabilities => [ 'tuner' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name         => 'Denon DSP',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'denon',
	address      => 'denon.test',
	dsp          => 'receiver',
	presets      => { movie => 'MOVIE' },
	capabilities => [ 'mode' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name         => 'Marantz Receiver',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'marantz',
	address      => 'marantz.test',
	capabilities => [ 'power', 'status' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name         => 'HTTP Check',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'http',
	address      => 'http.test',
	capabilities => [ 'power' ],
	commands     => { power_on => { method => 'GET', path => '/power/on' } },
});

sub run_step {
	my ($device, $set, @reply) = @_;
	my @call;
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => $device, set => $set },
		{},
	);
	return ($result, \@call);
}

# ------------------------------------------------------ power and the zone
{
	my ($result, $call) = run_step('denon_receiver', { power => 'on' },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(power => 'ON') },
	);
	ok($result->{'ok'}, 'a Denon power-on step succeeds');
	is($result->{'driver'}, 'network', 'it stays on the network driver');
	is($result->{'protocol'}, 'denon', 'and says which adapter ran');
	is($result->{'vendor'}, 'denon', 'with its vendor');
	is($result->{'applied'}, 1, 'one write was applied');
	is($result->{'assumed'}, 0, 'the readback confirmed it, so it is not assumed');
	is($result->{'zone'}, 'MainZone', 'the zone defaults to MainZone');
	is($result->{'state'}{'power'}, 'on', 'the read state is reported');
	is($call->[0][0], 'GET', 'the write is a GET');
	is($call->[0][1],
		'http://denon.test/MainZone/index.put.asp?cmd0=PutZone_OnOff%2FON',
		'to the zone write path with the OnOff command');
	is($call->[1][0], 'GET', 'the readback is a GET');
	is($call->[1][1], 'http://denon.test/goform/formMainZone_MainZoneXml.xml',
		'to the zone status XML');
	like($result->{'speech'}, qr/state read back/, 'the speech says the state was read back');
}

{
	my ($result, $call) = run_step('denon_den', { power => 'off' },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(power => 'OFF') },
	);
	ok($result->{'ok'}, 'a named zone succeeds');
	is($result->{'zone'}, 'Zone2', 'the device zone is used');
	is($result->{'assumed'}, 0, 'OFF confirms power off');
	is($call->[0][1],
		'http://denon.test:9000/Zone2/index.put.asp?cmd0=PutZone_OnOff%2FOFF',
		'power off is sent as OFF in the named zone');
	is($call->[1][1], 'http://denon.test:9000/goform/formZone2_Zone2Xml.xml',
		'the status read uses the named zone and port');
}

{
	my ($result, $call) = run_step('marantz_receiver', { power => 'on' },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(power => 'ON') },
	);
	ok($result->{'ok'}, 'a Marantz device dispatches to the same adapter');
	is($result->{'protocol'}, 'marantz', 'and keeps its own protocol word');
	is($result->{'vendor'}, 'marantz', 'and vendor word');
	is($result->{'assumed'}, 0, 'confirmed by the readback');
}

# ------------------------------------------------------------------- inputs
{
	my ($result, $call) = run_step('denon_receiver', { input => 'hdmi1' },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(input => 'HDMI1') },
	);
	ok($result->{'ok'}, 'an input step succeeds');
	is($result->{'assumed'}, 0, 'the readback confirms the input');
	like($call->[0][1], qr{cmd0=PutZone_InputFunction%2FHDMI1\z},
		'hdmi1 is mapped to HDMI1');
}

{
	my ($result, $call) = run_step('denon_input_map', { input => 'hdmi1' },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(input => 'HDMI3') },
	);
	ok($result->{'ok'}, 'the mapped input step succeeds');
	like($call->[0][1], qr{cmd0=PutZone_InputFunction%2FHDMI3\z},
		'the device input_map wins over the built-in map');
	is($result->{'assumed'}, 0, 'and the mapped readback confirms it');
}

{
	my ($result, $call) = run_step('denon_receiver', { input => 'stream' },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(input => 'NET') },
	);
	like($call->[0][1], qr{cmd0=PutZone_InputFunction%2FNET\z},
		'stream is mapped to NET');
	ok($result->{'ok'}, 'and runs');
}

{
	my ($result, $call) = run_step('denon_receiver', { input => 'opticalx' });
	ok(!$result->{'ok'}, 'an unmapped input is refused');
	is($result->{'unsupported'}, 1, 'as unsupported');
	like($result->{'error'}, qr/input_map/, 'pointing at input_map');
	is(scalar @{ $call }, 0, 'no request is made');
}

# --------------------------------------------------------------------- mute
{
	my ($result, $call) = run_step('denon_receiver', { mute => 'on' },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(mute => 'true') },
	);
	ok($result->{'ok'}, 'a mute step succeeds');
	like($call->[0][1], qr{cmd0=PutVolumeMute%2FON\z}, 'mute on is PutVolumeMute/ON');
	is($result->{'assumed'}, 0, 'true confirms mute on');
}

# ------------------------------------------------------------------- volume
{
	my ($result, $call) = run_step('denon_receiver', { volume => 50 },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(vol => '-40.0') },
	);
	ok($result->{'ok'}, 'a volume step succeeds');
	like($call->[0][1], qr{cmd0=PutMasterVolumeSet%2F-40\.0\z},
		'volume 50 maps to -40.0 dB with the default range');
	is($result->{'assumed'}, 0, 'the readback confirms the volume');
	is($result->{'state'}{'volume'}, 50, 'and maps it back to 50');
}

{
	my ($result, $call) = run_step('denon_quiet_range', { volume => 25 },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(vol => '-45.0') },
	);
	like($call->[0][1], qr{cmd0=PutMasterVolumeSet%2F-45\.0\z},
		'a configured dB range maps volume 25 to -45.0');
	ok($result->{'ok'}, 'and it runs');
}

{
	my ($result, $call) = run_step('denon_receiver', { volume => 101 });
	ok(!$result->{'ok'}, 'a volume outside 0..100 is refused');
	like($result->{'error'}, qr/volume '101' is not a whole number from 0 to 100/,
		'naming the range');
	is(scalar @{ $call }, 0, 'with no request');
}

{
	my ($result, $call) = run_step('denon_unsafe_range', { volume => 25 });
	ok(!$result->{'ok'}, 'an unsafe dB mapping is refused');
	is($result->{'unsupported'}, 1, 'as unsupported');
	like($result->{'error'}, qr/unsafe volume mapping/, 'naming the mapping');
	is(scalar @{ $call }, 0, 'with no request');
}

# --------------------------------------------------------------------- mode
{
	my ($result, $call) = run_step('denon_dsp', { mode => 'movie' },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(mode => 'MOVIE') },
	);
	ok($result->{'ok'}, 'a receiver-preset mode step succeeds');
	like($call->[0][1], qr{cmd0=PutSoundMode%2FMOVIE\z},
		'the preset is sent as the sound mode');
	is($result->{'dsp'}, 'receiver', 'the result names the receiver preset path');
	is($result->{'assumed'}, 0, 'and the readback confirms it');
}

# -------------------------------------------------------------- status read
{
	my ($result, $call) = run_step('denon_receiver', { status => 'any' },
		{ ok => 1, status => 200,
			body => denon_xml(power => 'ON', input => 'HDMI2', mode => 'MUSIC', mute => 'true', vol => '-20.0') },
	);
	ok($result->{'ok'}, 'a status-only step succeeds');
	is($result->{'read'}, 1, 'it is marked read');
	is($result->{'applied'}, 0, 'with nothing written');
	is($result->{'assumed'}, 0, 'and nothing assumed');
	is($result->{'capability'}, 'status', 'the capability is status');
	is($result->{'state'}{'power'}, 'on', 'power is parsed');
	is($result->{'state'}{'input'}, 'HDMI2', 'input is parsed');
	is($result->{'state'}{'sound_mode'}, 'MUSIC', 'the sound mode is parsed');
	is($result->{'state'}{'mute'}, 'on', 'mute true is on');
	is($result->{'state'}{'volume'}, 75, '-20.0 dB maps back to 75');
	is(scalar @{ $call }, 1, 'only one status request was made');
	is($call->[0][1], 'http://denon.test/goform/formMainZone_MainZoneXml.xml',
		'to the status XML path');
}

{
	my ($result, $call) = run_step('denon_receiver', { status => '' },
		{ ok => 1, status => 200, body => '<item><MainZone></MainZone></item>' },
	);
	ok(!$result->{'ok'}, 'a status with no Power value is refused');
	like($result->{'error'}, qr/carries no Power value/, 'naming the missing value');
}

# ------------------------------------------------------------ readback rules
{
	my ($result, $call) = run_step('denon_receiver', { power => 'on' },
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => denon_xml(power => 'OFF') },
	);
	ok($result->{'ok'}, 'a write the readback disagrees with still answers ok');
	is($result->{'assumed'}, 1, 'but is marked assumed');
	like($result->{'speech'}, qr/power is 'off', not 'on'/,
		'and the speech names the disagreement');
	is($result->{'state'}{'power'}, 'off', 'the actual read state is reported');
}

{
	my ($result, $call) = run_step('denon_receiver', { power => 'on' },
		{ ok => 1, status => 200 },
		{ ok => 0, error => 'the network request failed: timed out' },
	);
	ok($result->{'ok'}, 'a write with a failed status read still answers ok');
	is($result->{'assumed'}, 1, 'marked assumed');
	ok(!$result->{'readback'}{'ok'}, 'and the readback says it failed');
	like($result->{'speech'}, qr/status read failed/, 'the speech says why');
	ok(!exists $result->{'state'}, 'no state is claimed from a failed read');
}

# ------------------------------------------------------------ named failures
{
	my ($result, $call) = run_step('denon_no_address', { power => 'on' });
	ok(!$result->{'ok'}, 'a device with no address is refused');
	like($result->{'error'}, qr/names no address/, 'naming the address');
	is(scalar @{ $call }, 0, 'with no request');
}

{
	my ($result, $call) = run_step('denon_bad_zone', { power => 'on' });
	ok(!$result->{'ok'}, 'an invalid zone is refused');
	like($result->{'error'}, qr/invalid zone 'Main Zone'/, 'naming the zone');
	is(scalar @{ $call }, 0, 'with no request');
}

{
	my ($result, $call) = run_step('denon_den', { input => 'hdmi1' });
	ok(!$result->{'ok'}, 'an undeclared capability is refused');
	like($result->{'error'}, qr/does not declare capability 'input'/, 'naming the capability');
}

{
	my ($result, $call) = run_step('denon_tuner', { tuner => 'fm' });
	ok(!$result->{'ok'}, 'a capability the adapter does not implement is refused');
	is($result->{'unsupported'}, 1, 'as unsupported');
	like($result->{'error'}, qr/does not implement capability 'tuner'/, 'naming it');
}

{
	my ($result, $call) = run_step('denon_receiver', { power => 'on' },
		{ ok => 0, status => 500, error => 'the network device answered 500' },
	);
	ok(!$result->{'ok'}, 'a write the device refuses fails the step');
	is($result->{'code'}, 500, 'with the status code');
	like($result->{'error'}, qr/answered 500/, 'and the device answer');
}

{
	my ($result, $call) = run_step('denon_receiver', {});
	ok(!$result->{'ok'}, 'a step with no capability is refused');
	like($result->{'error'}, qr/names no capability/, 'naming the empty set');
}

# ------------------------------------------------- the generic map still runs
{
	my ($result, $call) = run_step('http_check', { power => 'on' },
		{ ok => 1, status => 200 },
	);
	ok($result->{'ok'}, 'protocol http still uses the generic command map');
	is($result->{'assumed'}, 1, 'with its assumed answer');
	is($call->[0][1], 'http://http.test/power/on', 'to the mapped path');
	ok(!exists $result->{'protocol'}, 'and no vendor protocol is added');
}

done_testing();
