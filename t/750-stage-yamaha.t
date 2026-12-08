# tests-for: lib/JawnOS/Stage/Driver.pm
# covers:    The first vendor network adapter behind the closed contract: a
#            network device whose `protocol` is `yamaha` (case-insensitive)
#            dispatches to the YXC adapter instead of the generic command map.
#            Covers the power/Standby, input (including the input_map override
#            and an unsafe unmapped value), mute, volume XML bodies, the linear
#            dB mapping and its configuration, the Basic_Status readback that
#            confirms a write (assumed 0), a disagreeing or failed readback
#            (assumed 1 with a reason), an explicit status read, a malformed
#            status, missing address, invalid zone, write failures and the
#            generic HTTP command map still behaving as before. The outbound
#            request helper is localized so no real network is touched.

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

# Start from an empty registry so no live snapshot leaks into the assertions.
subs::setting_setter({
	app => 'stage', setting => 'stage_device', device => 'all', value => '[]',
});
JawnOS::Stage::Devices::stage_device_list();   # ensure the table
subs::db_query('delete from stage_device');

my $YXC = '/YamahaRemoteControl/ctrl';

sub status_xml {
	my (%given) = @_;
	my $power = defined $given{'power'} ? $given{'power'} : 'On';
	my $input = defined $given{'input'} ? $given{'input'} : 'HDMI1';
	my $mute  = defined $given{'mute'}  ? $given{'mute'}  : 'Off';
	my $val   = defined $given{'val'}   ? $given{'val'}   : '-40.0';
	return '<YAMAHA_AV rsp="GET"><Main_Zone><Basic_Status>'
		. "<Power_Control><Power>$power</Power></Power_Control>"
		. "<Volume><Lvl><Val>$val</Val><Exp>50</Exp><Unit>dB</Unit></Lvl>"
		. "<Mute>$mute</Mute></Volume>"
		. "<Input><Input_Sel>$input</Input_Sel></Input>"
		. '</Basic_Status></Main_Zone></YAMAHA_AV>';
}

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Yamaha Receiver',
	room         => 'Living Room',
	kind         => 'receiver',
	driver       => 'network',
	host         => 'server',
	protocol     => 'Yamaha',       # case-insensitive
	address      => '127.0.0.1',
	capabilities => [ 'power', 'input', 'mute', 'volume', 'status' ],
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Yamaha Den',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'yamaha',
	address      => '127.0.0.1',
	port         => 9000,
	zone         => 'Zone_2',
	capabilities => [ 'power' ],
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Yamaha Input Map',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'yamaha',
	address      => '127.0.0.1',
	capabilities => [ 'input' ],
	input_map    => { hdmi1 => 'HDMI3' },
});

JawnOS::Stage::Devices::stage_device_save({
	name           => 'Yamaha Quiet Range',
	room           => 'Den',
	kind           => 'receiver',
	driver         => 'network',
	protocol       => 'yamaha',
	address        => '127.0.0.1',
	capabilities   => [ 'volume' ],
	volume_db_min  => -60,
	volume_db_max  => 0,
});

JawnOS::Stage::Devices::stage_device_save({
	name           => 'Yamaha Unsafe Range',
	room           => 'Den',
	kind           => 'receiver',
	driver         => 'network',
	protocol       => 'yamaha',
	address        => '127.0.0.1',
	capabilities   => [ 'volume' ],
	volume_db_min  => 0,
	volume_db_max  => -20,
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Yamaha No Address',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'yamaha',
	capabilities => [ 'power' ],
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Yamaha Bad Zone',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'yamaha',
	address      => '127.0.0.1',
	zone         => 'Main Zone',
	capabilities => [ 'power' ],
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'HTTP Receiver',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'http',
	address      => '127.0.0.1',
	capabilities => [ 'power' ],
	commands     => { power_on => { method => 'GET', path => '/power/on' } },
});

# ------------------------------------------------------ power and the zone
{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(power => 'On') },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { power => 'on' } },
		{},
	);
	ok($result->{'ok'}, 'a Yamaha power-on step succeeds');
	is($result->{'driver'}, 'network', 'it stays on the network driver');
	is($result->{'protocol'}, 'yamaha', 'and says which adapter ran');
	is($result->{'applied'}, 1, 'one write was applied');
	is($result->{'assumed'}, 0, 'the readback confirmed it, so it is not assumed');
	is($result->{'zone'}, 'Main_Zone', 'the zone defaults to Main_Zone');
	is($result->{'state'}{'power'}, 'on', 'the read state is reported');
	is($call[0][0], 'POST', 'the write is a POST');
	is($call[0][1], "http://127.0.0.1$YXC", 'to the YXC control path');
	like($call[0][2],
		qr{<YAMAHA_AV cmd="PUT"><Main_Zone><Power_Control><Power>On</Power></Power_Control></Main_Zone></YAMAHA_AV>},
		'the power body is the YXC PUT form');
	is($call[0][3]{'Content-Type'}, 'text/xml; charset=utf-8',
		'the body is declared as XML');
	like($call[1][2], qr{<YAMAHA_AV cmd="GET"><Main_Zone><Basic_Status>GetParam</Basic_Status>},
		'the readback is a Basic_Status GET');
	like($result->{'speech'}, qr/state read back/, 'the speech says the state was read back');
}

{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(power => 'Standby') },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_den', set => { power => 'off' } },
		{},
	);
	ok($result->{'ok'}, 'a named zone succeeds');
	is($result->{'zone'}, 'Zone_2', 'the device zone is used');
	is($result->{'assumed'}, 0, 'Standby confirms power off');
	like($call[0][2],
		qr{<YAMAHA_AV cmd="PUT"><Zone_2><Power_Control><Power>Standby</Power></Power_Control></Zone_2>},
		'power off is sent as Standby in the named zone');
	is($call[0][1], "http://127.0.0.1:9000$YXC", 'the device port is used');
}

# ------------------------------------------------------------------- inputs
{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(input => 'HDMI1') },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { input => 'hdmi1' } },
		{},
	);
	ok($result->{'ok'}, 'an input step succeeds');
	is($result->{'assumed'}, 0, 'the readback confirms the input');
	like($call[0][2], qr{<Input><Input_Sel>HDMI1</Input_Sel></Input>},
		'hdmi1 is mapped to HDMI1');
}

{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(input => 'OPTICAL1') },
	);

	JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { input => 'optical' } },
		{},
	);
	like($call[0][2], qr{<Input_Sel>OPTICAL1</Input_Sel>},
		'optical is mapped to OPTICAL1');

	@call = ();
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(input => 'NET') },
	);
	JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { input => 'stream' } },
		{},
	);
	like($call[0][2], qr{<Input_Sel>NET</Input_Sel>},
		'stream is mapped to NET');
}

{
	my $called = 0;
	local *JawnOS::Stage::Driver::_http_request = sub {
		$called++;
		return { ok => 1, status => 200 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { input => 'bluray' } },
		{},
	);
	is($result->{'ok'}, 0, 'an input with no safe mapping fails');
	ok($result->{'unsupported'}, 'and is marked unsupported');
	like($result->{'error'}, qr/no safe mapping for input 'bluray'/, 'naming the input');
	like($result->{'error'}, qr/input_map/, 'and pointing at the override');
	is($called, 0, 'nothing reaches the device');
}

{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(input => 'HDMI3') },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_input_map', set => { input => 'hdmi1' } },
		{},
	);
	ok($result->{'ok'}, 'an input_map override succeeds');
	is($result->{'assumed'}, 0, 'and is confirmed');
	like($call[0][2], qr{<Input_Sel>HDMI3</Input_Sel>},
		'the device input_map wins over the built-in table');
}

# --------------------------------------------------------------------- mute
{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(mute => 'On') },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { mute => 'on' } },
		{},
	);
	ok($result->{'ok'}, 'a mute step succeeds');
	is($result->{'assumed'}, 0, 'the readback confirms mute on');
	like($call[0][2], qr{<Volume><Mute>On</Mute></Volume>},
		'mute on is the YXC On form');
}

# ------------------------------------------------------------------- volume
{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(val => '-40.0') },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { volume => '50' } },
		{},
	);
	ok($result->{'ok'}, 'a volume step succeeds');
	is($result->{'assumed'}, 0, 'the readback confirms the level');
	like($call[0][2],
		qr{<Volume><Lvl><Val>-40.0</Val><Exp>50</Exp><Unit>dB</Unit></Lvl></Volume>},
		'volume 50 is -40.0 dB on the default -80..0 range');
	is($result->{'state'}{'volume'}, 50, 'the readback maps back to 50');
	is($result->{'state'}{'volume_db'}, -40, 'and reports the dB value');
}

{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(val => '-45.0') },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_quiet_range', set => { volume => '25' } },
		{},
	);
	ok($result->{'ok'}, 'a configured dB range succeeds');
	is($result->{'assumed'}, 0, 'and is confirmed');
	like($call[0][2], qr{<Val>-45.0</Val><Exp>25</Exp>},
		'volume 25 on -60..0 is -45.0 dB and Exp 25');
}

{
	my $called = 0;
	local *JawnOS::Stage::Driver::_http_request = sub {
		$called++;
		return { ok => 1, status => 200 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_unsafe_range', set => { volume => '25' } },
		{},
	);
	is($result->{'ok'}, 0, 'an inverted dB range is refused');
	ok($result->{'unsupported'}, 'and marked unsupported');
	like($result->{'error'}, qr/unsafe volume mapping/, 'naming the unsafe mapping');
	is($called, 0, 'nothing reaches the device');
}

{
	my $called = 0;
	local *JawnOS::Stage::Driver::_http_request = sub {
		$called++;
		return { ok => 1, status => 200 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { volume => '101' } },
		{},
	);
	is($result->{'ok'}, 0, 'a volume outside 0..100 fails');
	like($result->{'error'}, qr/not a whole number from 0 to 100/, 'and says so');
	is($called, 0, 'nothing reaches the device');
}

# -------------------------------------------------------------- readbacks
{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 1, status => 200, body => status_xml(power => 'Standby') },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { power => 'on' } },
		{},
	);
	ok($result->{'ok'}, 'the write itself succeeded');
	is($result->{'assumed'}, 1, 'but a disagreeing readback leaves it assumed');
	is($result->{'state'}{'power'}, 'off', 'the state that was actually read is reported');
	like($result->{'speech'}, qr/state not confirmed/, 'the speech says it is not confirmed');
	like($result->{'speech'}, qr/power is 'off', not 'on'/, 'and names the disagreement');
}

{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200 },
		{ ok => 0, status => 500, code => 500, error => 'the network device answered 500' },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { power => 'on' } },
		{},
	);
	ok($result->{'ok'}, 'a failed readback does not undo the write');
	is($result->{'assumed'}, 1, 'it stays assumed');
	is($result->{'readback'}{'ok'}, 0, 'the readback is marked failed');
	is($result->{'state'}, undef, 'and no state is claimed');
	like($result->{'speech'}, qr/status read failed/, 'the speech names the failed read');
}

# ------------------------------------------------------------- status step
{
	my (@call, @reply);
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return shift @reply if @reply;
		return { ok => 1, status => 200 };
	};
	@reply = (
		{ ok => 1, status => 200,
			body => status_xml(power => 'On', input => 'HDMI1', mute => 'Off', val => '-40.0') },
	);

	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { status => 'read' } },
		{},
	);
	ok($result->{'ok'}, 'a status read succeeds');
	is($result->{'applied'}, 0, 'nothing was written');
	is($result->{'assumed'}, 0, 'the state was read');
	ok($result->{'read'}, 'and is marked as a read');
	is($result->{'state'}{'power'}, 'on', 'power is parsed');
	is($result->{'state'}{'input'}, 'HDMI1', 'input is parsed');
	is($result->{'state'}{'mute'}, 'off', 'mute is parsed');
	is($result->{'state'}{'volume'}, 50, 'volume is parsed and mapped');
	like($result->{'speech'}, qr/read 'yamaha_receiver' through Yamaha YXC/,
		'the speech says it read the state');
	is(scalar @call, 1, 'one request was made');
	like($call[0][2], qr/cmd="GET"/, 'the read is a YXC GET command');
}

{
	my @call;
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return { ok => 1, status => 200, body => '<YAMAHA_AV><Main_Zone>' };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { status => 'read' } },
		{},
	);
	is($result->{'ok'}, 0, 'a malformed status answer fails the read');
	like($result->{'error'}, qr/carries no Power value/, 'and names the missing field');
	is($result->{'state'}, undef, 'no state is invented');
}

# ----------------------------------------------------------- named failures
{
	my $called = 0;
	local *JawnOS::Stage::Driver::_http_request = sub {
		$called++;
		return { ok => 1, status => 200 };
	};

	my $no_address = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_no_address', set => { power => 'on' } },
		{},
	);
	is($no_address->{'ok'}, 0, 'a Yamaha device without an address fails');
	like($no_address->{'error'}, qr/names no address for the network driver/, 'and says why');
	is($no_address->{'protocol'}, 'yamaha', 'still on the Yamaha adapter');

	my $bad_zone = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_bad_zone', set => { power => 'on' } },
		{},
	);
	is($bad_zone->{'ok'}, 0, 'an invalid zone fails');
	like($bad_zone->{'error'}, qr/names an invalid zone 'Main Zone'/, 'and names it');

	my $undeclared = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_den', set => { input => 'hdmi1' } },
		{},
	);
	is($undeclared->{'ok'}, 0, 'an undeclared capability fails');
	like($undeclared->{'error'}, qr/does not declare capability 'input'/, 'and names it');

	is($called, 0, 'no refused step reaches the network');
}

{
	local *JawnOS::Stage::Driver::_http_request = sub {
		return { ok => 0, status => 503, code => 503, error => 'the network device answered 503' };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'yamaha_receiver', set => { power => 'on' } },
		{},
	);
	is($result->{'ok'}, 0, 'a non-2xx write fails the step');
	is($result->{'code'}, 503, 'the status is reported');
	is($result->{'status'}, 503, 'as code and status');
	is($result->{'applied'}, 0, 'with nothing applied');
	like($result->{'error'}, qr/answered 503/, 'and the answer is named');
}

# --------------------------------------- the generic command map is unchanged
{
	my @call;
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return { ok => 1, status => 200 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'http_receiver', set => { power => 'on' } },
		{},
	);
	ok($result->{'ok'}, 'an http command-map device still succeeds');
	is($result->{'driver'}, 'network', 'on the network driver');
	is($result->{'assumed'}, 1, 'still assumed: no readback on the generic path');
	ok(!defined $result->{'protocol'}, 'and it does not claim the Yamaha adapter');
	is($call[0][0], 'GET', 'it uses the command map method');
	is($call[0][1], 'http://127.0.0.1/power/on', 'and the command map path');
	is(scalar @call, 1, 'with no extra status read');
}

done_testing();
