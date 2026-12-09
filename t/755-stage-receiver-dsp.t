# tests-for: lib/JawnOS/Stage/Driver.pm lib/JawnOS/Stage/Devices.pm
# covers:    The receiver DSP preset adapter behind the closed contract: a
#            network device with `dsp => 'receiver'` maps a house mode to its
#            own `presets` entry and sends it through the generic command map or
#            the Yamaha YXC adapter. Covers the preset translation, the result's
#            dsp/mode/preset fields, an unknown mode, the Yamaha DSP_Program
#            body and its Basic_Status readback (confirmed and disagreed), the
#            no-readback case, and the save-time validation (`receiver` needs a
#            network driver and a presets map). The outbound request helper is
#            localized so no real network is touched.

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

my @requests;
my $status_body = '';
local *JawnOS::Stage::Driver::_http_request = sub {
	my ($method, $url, $body, $headers) = @_;
	push @requests, { method => $method, url => $url, body => $body, headers => $headers };
	return { ok => 1, status => 200, body => $status_body };
};

# ------------------------------------------------------- save-time validation
{
	my $sound = JawnOS::Stage::Devices::stage_device_save({
		name => 'Sound Receiver', kind => 'receiver', driver => 'sound',
		address => 'alsa_output.den', dsp => 'receiver',
		presets => { movie => 'Movie' }, capabilities => ['mode'],
	});
	is($sound->{'ok'}, 0, 'a receiver DSP on the sound driver is refused');
	like($sound->{'error'}, qr/needs a network driver/, 'and says why');

	my $bare = JawnOS::Stage::Devices::stage_device_save({
		name => 'Bare Receiver', kind => 'receiver', driver => 'network',
		address => '127.0.0.1', dsp => 'receiver', capabilities => ['mode'],
	});
	is($bare->{'ok'}, 0, 'a receiver DSP without presets is refused');
	like($bare->{'error'}, qr/needs a presets map/, 'and says why');

	my $object = JawnOS::Stage::Devices::stage_device_save({
		name => 'Bad Presets', kind => 'receiver', driver => 'network',
		address => '127.0.0.1', dsp => 'receiver', presets => 'Movie',
		capabilities => ['mode'],
	});
	is($object->{'ok'}, 0, 'a presets value that is not an object is refused');
	like($object->{'error'}, qr/presets must be an object/, 'and says why');
}

# ------------------------------------------------------------ generic network
my $generic = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Preset Receiver',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	address      => '127.0.0.1',
	capabilities => ['mode'],
	dsp          => 'receiver',
	presets      => { movie => 'Movie', action => 'Action' },
	commands     => {
		mode => { method => 'POST', path => '/preset', body => '{"preset":"{value}"}' },
	},
});
ok($generic->{'ok'}, 'a receiver with its own preset map saves');
is($generic->{'device'}{'dsp'}, 'receiver', 'the receiver owner survives the payload');
is($generic->{'device'}{'presets'}{'movie'}, 'Movie', 'and the preset map survives');

{
	@requests = ();
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'preset_receiver', set => { mode => 'action' } }, {},
	);
	ok($result->{'ok'}, 'the action preset step succeeds');
	is($result->{'applied'}, 1, 'one network command was sent');
	is($result->{'assumed'}, 1, 'the generic path has no readback');
	is($result->{'dsp'}, 'receiver', 'the receiver DSP is named');
	is($result->{'mode'}, 'action', 'the house mode is carried');
	is($result->{'preset'}, 'Action', 'the receiver preset is carried');
	is($result->{'value'}, 'action', 'the result speaks the mode, not the preset');
	is(scalar @requests, 1, 'one request was made');
	is($requests[0]{'method'}, 'POST', 'the command method is used');
	is($requests[0]{'url'}, 'http://127.0.0.1/preset', 'the command path is used');
	is($requests[0]{'body'}, '{"preset":"Action"}', 'the preset replaces {value}');
}

{
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'preset_receiver', set => { mode => 'disco' } }, {},
	);
	ok(!$result->{'ok'}, 'an unmapped mode is refused');
	like($result->{'error'}, qr/no preset for mode 'disco'/, 'and names the mode');
	like($result->{'error'}, qr/action, movie/, 'and lists the modes the device has');
}

# ------------------------------------------------------------------- Yamaha
my $yamaha = JawnOS::Stage::Devices::stage_device_save({
	name         => 'Preset Yamaha',
	room         => 'Den',
	kind         => 'receiver',
	driver       => 'network',
	protocol     => 'yamaha',
	address      => '127.0.0.1',
	capabilities => ['mode'],
	dsp          => 'receiver',
	presets      => { movie => 'Sci-Fi', action => 'Action' },
});
ok($yamaha->{'ok'}, 'a Yamaha receiver with presets saves');

{
	$status_body = '<YAMAHA_AV rsp="GET"><Main_Zone><Basic_Status>'
		. '<Power_Control><Power>On</Power></Power_Control>'
		. '<DSP><DSP_Program><Param>Sci-Fi</Param></DSP_Program></DSP>'
		. '<Volume><Lvl><Val>-40.0</Val><Exp>50</Exp><Unit>dB</Unit></Lvl>'
		. '<Mute>Off</Mute></Volume>'
		. '<Input><Input_Sel>HDMI1</Input_Sel></Input>'
		. '</Basic_Status></Main_Zone></YAMAHA_AV>';
	@requests = ();
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'preset_yamaha', set => { mode => 'movie' } }, {},
	);
	ok($result->{'ok'}, 'the Yamaha preset step succeeds');
	is($result->{'dsp'}, 'receiver', 'the receiver DSP is named');
	is($result->{'mode'}, 'movie', 'the house mode is carried');
	is($result->{'preset'}, 'Sci-Fi', 'the Yamaha preset is carried');
	is($result->{'assumed'}, 0, 'the readback confirms the DSP program');
	is($result->{'state'}{'dsp'}, 'Sci-Fi', 'the read state carries the program');
	is(scalar @requests, 2, 'the write and the status read were both sent');
	like($requests[0]{'body'}, qr{<DSP><DSP_Program><Param>Sci-Fi</Param></DSP_Program></DSP>},
		'the YXC body names the DSP program');
	like($requests[1]{'body'}, qr{Basic_Status>}, 'the second request is the status read');
}

{
	$status_body = '<YAMAHA_AV rsp="GET"><Main_Zone><Basic_Status>'
		. '<Power_Control><Power>On</Power></Power_Control>'
		. '<DSP><DSP_Program><Param>Straight</Param></DSP_Program></DSP>'
		. '</Basic_Status></Main_Zone></YAMAHA_AV>';
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'preset_yamaha', set => { mode => 'movie' } }, {},
	);
	is($result->{'assumed'}, 1, 'a disagreeing readback is not confirmation');
	like($result->{'speech'}, qr/DSP program is 'Straight'/, 'and the speech names it');
}

{
	$status_body = '<YAMAHA_AV rsp="GET"><Main_Zone><Basic_Status>'
		. '<Power_Control><Power>On</Power></Power_Control>'
		. '</Basic_Status></Main_Zone></YAMAHA_AV>';
	my $result = JawnOS::Stage::Driver::stage_apply_step(
		undef, { type => 'device', device => 'preset_yamaha', set => { mode => 'movie' } }, {},
	);
	is($result->{'assumed'}, 1, 'a status without a DSP program is not confirmation');
	like($result->{'speech'}, qr/did not report a DSP program/, 'and the speech says so');
}

done_testing();
