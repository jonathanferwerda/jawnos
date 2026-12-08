# tests-for: lib/JawnOS/Stage/Driver.pm
# covers:    The first network receiver driver behind the closed contract: a
#            data-only `commands` map on a network device, `capability_value`
#            before `capability` lookup, `{value}` substitution in a GET path
#            and a POST body, the base URL built from address/protocol/port,
#            non-secret headers, and the named failures (missing device,
#            undeclared capability, missing command, missing address,
#            unsupported protocol/method, a 500 and a transport error). The
#            outbound request helper is localized so no real network is touched.
#            An IR step and a sound step still dispatch to their own drivers.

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
	sound_kind_normalize sound_volume_valid
);

# Start from an empty registry so no live snapshot leaks into the assertions.
subs::setting_setter({
	app => 'stage', setting => 'stage_device', device => 'all', value => '[]',
});

my $receiver = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Network Receiver',
	room         => 'Living Room',
	kind         => 'receiver',
	driver       => 'network',
	host         => 'server',
	protocol     => 'http',
	address      => '127.0.0.1',
	port         => 8080,
	capabilities => [ 'power', 'input', 'volume', 'mute' ],
	commands     => {
		power_on    => { method => 'GET',  path => '/power/on' },
		input_hdmi1 => { method => 'GET',  path => '/input/hdmi1' },
		input       => { method => 'POST', path => '/input', body => '{"input":"{value}"}' },
		volume      => { method => 'GET',  path => '/volume/{value}' },
	},
	headers      => { 'X-Test' => 'stage' },
});
ok($receiver->{'ok'}, 'a network receiver saves');
is($receiver->{'device'}{'driver'}, 'network', 'on the network driver');
is($receiver->{'device'}{'address'}, '127.0.0.1', 'the address is kept');
is($receiver->{'device'}{'port'}, 8080, 'the port is kept');
is($receiver->{'device'}{'commands'}{'volume'}{'path'}, '/volume/{value}',
	'the command map is preserved as an unknown driver field');
is($receiver->{'device'}{'headers'}{'X-Test'}, 'stage',
	'the non-secret headers are preserved');

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Scheme Receiver',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	address      => 'http://receiver.test',
	port         => 8080,
	capabilities => [ 'power' ],
	commands     => { power_on => { method => 'GET', path => '/power/on' } },
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Port Receiver',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	address      => 'http://receiver.test:9000',
	port         => 8080,
	capabilities => [ 'power' ],
	commands     => { power_on => { method => 'GET', path => '/power/on' } },
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'No Address Receiver',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	capabilities => [ 'power' ],
	commands     => { power_on => { method => 'GET', path => '/power/on' } },
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Bad Method Receiver',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	address      => '127.0.0.1',
	capabilities => [ 'power' ],
	commands     => { power_on => { method => 'DELETE', path => '/power/on' } },
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Snmp Receiver',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'snmp',
	address      => '127.0.0.1',
	capabilities => [ 'power' ],
	commands     => { power_on => { method => 'GET', path => '/power/on' } },
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'No Map Receiver',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	address      => '127.0.0.1',
	capabilities => [ 'power' ],
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Network Test TV',
	room         => 'Den',
	kind         => 'tv',
	driver       => 'ir',
	address      => 'chip-1',
	capabilities => [ 'power' ],
	remotes      => { power => 'TV Power' },
});

JawnOS::Stage::Devices::stage_device_save({
	name         => 'Network Test Amp',
	room         => 'Den',
	kind         => 'amp',
	driver       => 'sound',
	address      => 'alsa_output.test',
	capabilities => [ 'volume' ],
});

# ------------------------------------------------- GET path substitution
{
	my @call;
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return { ok => 1, status => 200 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'network_receiver', set => { input => 'hdmi1' } },
		{},
	);
	ok($result->{'ok'}, 'a GET input step succeeds on a 2xx');
	is($result->{'driver'}, 'network', 'on the network driver');
	is($result->{'applied'}, 1, 'and is applied');
	is($result->{'assumed'}, 1, 'but assumed: there is no state readback');
	is($result->{'skipped'}, 0, 'and not skipped');
	is($result->{'device'}, 'network_receiver', 'the device is named');
	is($result->{'capability'}, 'input', 'the capability is named');
	is($result->{'value'}, 'hdmi1', 'the value is echoed');
	is($result->{'method'}, 'GET', 'the method is named');
	is($result->{'code'}, 200, 'the status code is named');
	is($result->{'status'}, 200, 'as code and status');
	is_deeply($call[0], [
		'GET', 'http://127.0.0.1:8080/input/hdmi1', undef,
		{ 'X-Test' => 'stage' },
	], 'the value-specific command wins and the non-secret header rides along');
	like($result->{'speech'}, qr/state not read back/, 'the speech says no state was read');
}

# ---------------------------------------------- volume path substitution
{
	my @call;
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return { ok => 1, status => 204 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'network_receiver', set => { volume => '35' } },
		{},
	);
	ok($result->{'ok'}, 'a volume step succeeds on 204');
	is($call[0][1], 'http://127.0.0.1:8080/volume/35',
		'{value} is substituted into the path');
	is($result->{'code'}, 204, 'the 204 is reported');
}

# ------------------------------------------------- POST body substitution
{
	my @call;
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @call, [ @_ ];
		return { ok => 1, status => 200 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef,
		{ type => 'device', device => 'network_receiver', set => { input => 'optical' } },
		{},
	);
	ok($result->{'ok'}, 'a POST input step succeeds');
	is($call[0][0], 'POST', 'it uses the command method');
	is($call[0][1], 'http://127.0.0.1:8080/input', 'the bare capability command is the fallback');
	is($call[0][2], '{"input":"optical"}', '{value} is substituted into the body');
	is($call[0][3]{'Content-Type'}, 'application/json',
		'a body gets a JSON content type');
	is($call[0][3]{'X-Test'}, 'stage', 'device headers still ride along');
}

# -------------------------------------------- scheme and port are respected
{
	my @url;
	local *JawnOS::Stage::Driver::_http_request = sub {
		push @url, $_[1];
		return { ok => 1, status => 200 };
	};
	JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'scheme_receiver', set => { power => 'on' } }, {},
	);
	is($url[0], 'http://receiver.test:8080/power/on',
		'a bare scheme keeps its scheme and gets the port'); 

	JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'port_receiver', set => { power => 'on' } }, {},
	);
	is($url[1], 'http://receiver.test:9000/power/on',
		'an address that already has a port is not given a second one');
}

# ------------------------------------------------------ named failures
{
	my $called = 0;
	local *JawnOS::Stage::Driver::_http_request = sub {
		$called++;
		return { ok => 1, status => 200 };
	};

	my $missing = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'no_such_device', set => { power => 'on' } }, {},
	);
	is($missing->{'ok'}, 0, 'a missing device fails');
	like($missing->{'error'}, qr/no device named 'no_such_device'/, 'and names it');

	my $undeclared = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'network_receiver', set => { look => 'movie' } }, {},
	);
	is($undeclared->{'ok'}, 0, 'an undeclared capability fails');
	like($undeclared->{'error'}, qr/does not declare capability 'look'/, 'and names it');

	my $no_command = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'network_receiver', set => { mute => 'on' } }, {},
	);
	is($no_command->{'ok'}, 0, 'a capability with no command fails');
	like($no_command->{'error'}, qr/no network command for capability 'mute'/, 'and names it');
	is($no_command->{'driver'}, 'network', 'still on the network driver');

	my $no_address = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'no_address_receiver', set => { power => 'on' } }, {},
	);
	is($no_address->{'ok'}, 0, 'a network device without an address fails');
	like($no_address->{'error'}, qr/names no address for the network driver/, 'and says why');

	my $no_map = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'no_map_receiver', set => { power => 'on' } }, {},
	);
	is($no_map->{'ok'}, 0, 'a network device with no command map is refused');
	ok($no_map->{'unsupported'}, 'and stays marked unsupported');
	like($no_map->{'error'}, qr/'network' driver is not implemented/,
		'with the legacy driver wording kept for an unconfigured row');

	my $bad_method = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'bad_method_receiver', set => { power => 'on' } }, {},
	);
	is($bad_method->{'ok'}, 0, 'an unsupported method fails');
	like($bad_method->{'error'}, qr/unsupported method 'DELETE'/, 'and names the method');

	my $bad_protocol = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'snmp_receiver', set => { power => 'on' } }, {},
	);
	is($bad_protocol->{'ok'}, 0, 'an unsupported protocol fails');
	like($bad_protocol->{'error'}, qr/unsupported network protocol 'snmp'/, 'and names it');

	is($called, 0, 'no refused step reaches the network');
}

# ------------------------------------------------------------ HTTP answers
{
	local *JawnOS::Stage::Driver::_http_request = sub {
		return { ok => 0, status => 500, code => 500, error => 'the network device answered 500' };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'network_receiver', set => { volume => '30' } }, {},
	);
	is($result->{'ok'}, 0, 'a 500 fails the step');
	is($result->{'driver'}, 'network', 'on the network driver');
	is($result->{'applied'}, 0, 'and applies nothing');
	is($result->{'code'}, 500, 'the status is reported');
	is($result->{'status'}, 500, 'as code and status');
	like($result->{'error'}, qr/answered 500/, 'and the answer is named');
}

{
	local *JawnOS::Stage::Driver::_http_request = sub {
		return { ok => 0, error => 'the network request failed: connection refused' };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'network_receiver', set => { power => 'on' } }, {},
	);
	is($result->{'ok'}, 0, 'a transport error fails the step');
	like($result->{'error'}, qr/connection refused/, 'and names the transport failure');
	is($result->{'applied'}, 0, 'with nothing applied');
}

# ------------------------------------------ the other drivers still dispatch
{
	my @call;
	local *subs::remote_send = sub {
		push @call, [ @_ ];
		return { ok => 1, sent => 1 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'network_test_tv', set => { power => 'on' } }, {},
	);
	ok($result->{'ok'}, 'an IR step still succeeds');
	is($result->{'driver'}, 'ir', 'on the IR driver');
	is($result->{'assumed'}, 1, 'and is still assumed');
	is($result->{'remote'}, 'TV Power', 'with the learned remote');
	is($call[0][0]{'name'}, 'TV Power', 'the board received the remote');
}

{
	my @call;
	local *subs::sound_set = sub {
		push @call, [ @_ ];
		return { ok => 1 };
	};
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'network_test_amp', set => { volume => '40' } }, {},
	);
	ok($result->{'ok'}, 'a sound step still succeeds');
	is($result->{'driver'}, 'sound', 'on the sound driver');
	is($result->{'assumed'}, 0, 'and is still two-way');
	is_deeply($call[0], [ 'output', 'alsa_output.test', '40' ],
		'Sound received the write');
}

done_testing();
