# tests-for: lib/JawnOS/Stage/Codes.pm lib/JawnOS/Controller/manager_stage.pm lib/JawnOS/Routes/manager_stage.pm lib/JawnOS/Domain/Remotes.pm lib/JawnOS/Stage/Remote.pm lib/JawnOS/Stage/Driver.pm lib/JawnOS/Domain/Migrations.pm database/schema.sql public/js/manager/stage_remote.js public/js/manager/stage/03_device_editor.js templates/apps/stage.html.ep perl/help/topics_apps.pl
# covers:    The Stage online remote-code library and the Remote pill's handset:
#            the IRDB CSV and LIRC XML parsers map a source's own button names to
#            the handset's canonical names and to a NEC address/command or a Sony SIRC raw frame, the
#            climate aliases reach the handset's Mode/Fan/Temp/Humidity/Swing
#            keys, a source kind names a TV, stereo or heat-pump skin, one-press
#            setup imports the probable set and saves a device's merged remotes,
#            the catalogue names Toshiba and Polaroid without a network call, the
#            chosen-button picker honours an explicit list, the new routes and
#            controller actions exist, the page draws a right-hand handset with a
#            watch behind it, the library and Pico-learn flows are wired to the
#            routes, and the help topic describes them.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use JawnOS::Stage::Codes ();
use JawnOS::Stage::Devices ();

my $root = root();

sub button_by_name {
	my ($buttons, $name) = @_;
	for my $button ( @{ $buttons || [] } ) {
		return $button if ($button->{'name'} // '') eq $name;
	}
	return undef;
}

sub canonical_of {
	my ($raw) = @_;
	my $csv = "functionname,protocol,device,subdevice,function\n$raw,NEC1,64,-1,1\n";
	my $parsed = JawnOS::Stage::Codes::stage_code_parse('IRDB', $csv);
	return $parsed->[0]{'name'};
}

# ------------------------------------------------------------------- IRDB CSV

my $csv = <<'CSV';
functionname,protocol,device,subdevice,function
POWER,NEC1,64,-1,18
INPUT SOURCE,NEC1,64,-1,15
TV/VIDEO,NEC1,64,-1,15
VOLUME +,NEC1,64,-1,26
VOLUME -,NEC1,64,-1,30
MUTE,NEC1,64,-1,16
CHANNEL +,NEC1,64,-1,27
CHANNEL -,NEC1,64,-1,31
MENU/ENTER,NEC1,64,-1,128
ENTER,NEC1,64,-1,23
EXIT,NEC1,64,-1,88
CHANNEL +/CURSOR UP,NEC1,64,-1,27
CHANNEL -/CURSOR DN,NEC1,64,-1,31
VOLUME -/CURSOR LT,NEC1,64,-1,30
VOLUME +/CURSOR RT,NEC1,64,-1,26
0,NEC1,64,-1,0
1,NEC1,64,-1,1
9,NEC1,64,-1,9
CSV

my $irdb = JawnOS::Stage::Codes::stage_code_parse('IRDB', $csv);
ok(ref $irdb eq 'ARRAY' && scalar @{$irdb} >= 15, 'the IRDB CSV parses into buttons');
is($irdb->[0]{'raw_name'}, 'POWER', 'the source name is kept');
is($irdb->[0]{'name'}, 'Power', 'the handset name is canonical');
is($irdb->[0]{'address'}, 64, 'the NEC address is the device');
is($irdb->[0]{'command'}, 18, 'the NEC command is the function');
is($irdb->[0]{'protocol'}, 'NEC', 'the protocol is NEC');
is(button_by_name($irdb, 'Volume Up')->{'command'}, 26, 'a canonical volume key maps');
is(button_by_name($irdb, 'OK')->{'command'}, 23, 'ENTER is OK on the handset');
is(button_by_name($irdb, 'Back')->{'command'}, 88, 'EXIT is Back on the handset');
is(button_by_name($irdb, 'Up')->{'command'}, 27, 'the up cursor is the channel-up code');
is(button_by_name($irdb, '0')->{'command'}, 0, 'a digit keeps its own command');
is(button_by_name($irdb, '0')->{'canonical'}, 1, 'a digit is a handset key');

# -------------------------------------------------------- climate aliases

my @climate = (
	[ 'Mode',              'Mode'          ],
	[ 'KEY_MODE',          'Mode'          ],
	[ 'Operation Mode',    'Mode'          ],
	[ 'Operation',         'Mode'          ],
	[ 'Fan',               'Fan'           ],
	[ 'KEY_FAN',           'Fan'           ],
	[ 'Fan Speed',         'Fan'           ],
	[ 'Fan Speed +',       'Fan'           ],
	[ 'Fan+',              'Fan'           ],
	[ 'Temp +',            'Temp Up'       ],
	[ 'Temp+',             'Temp Up'       ],
	[ 'Temperature Up',    'Temp Up'       ],
	[ 'KEY_TEMPERATUREUP', 'Temp Up'       ],
	[ 'Temp -',            'Temp Down'     ],
	[ 'KEY_TEMPDOWN',      'Temp Down'     ],
	[ 'Humidity -',        'Humidity Down' ],
	[ 'Humidity+',         'Humidity Up'   ],
	[ 'Hum-',              'Humidity Down' ],
	[ 'KEY_HUMIDITYUP',    'Humidity Up'   ],
	[ 'Swing V',           'Swing'         ],
	[ 'Swing Horizontal',  'Swing'         ],
	[ 'KEY_LOUVER',        'Swing'         ],
	[ 'Timer',             'Timer'         ],
	[ 'Powerful',          'Turbo'         ],
	[ 'Energy Saving',     'Eco'           ],
	[ 'KEY_SLEEP',         'Sleep'         ],
	[ 'KEY_SOURCE',        'Input'         ],
	[ 'Band',              'Input'         ],
	[ 'Tuner',             'Input'         ],
);
for my $case ( @climate ) {
	is(canonical_of($case->[0]), $case->[1],
		"$case->[0] canonicalizes to $case->[1]");
}

# A cycle word names a mode, not the cycle key, so it is not folded into Mode.
for my $word (qw(Auto Heat Cool Dry)) {
	isnt(canonical_of($word), 'Mode', "$word is not the Mode key");
}

# -------------------------------------------------------------- the skins

is(JawnOS::Stage::Codes::stage_code_skin('AC'), 'heatpump', 'an AC is a heat-pump skin');
is(JawnOS::Stage::Codes::stage_code_skin('heatpump'), 'heatpump', 'heatpump is a heat-pump skin');
is(JawnOS::Stage::Codes::stage_code_skin('dehumidifier'), 'heatpump', 'a dehumidifier is a heat-pump skin');
is(JawnOS::Stage::Codes::stage_code_skin('Air Conditioner'), 'heatpump', 'an air conditioner is a heat-pump skin');
is(JawnOS::Stage::Codes::stage_code_skin('stereo'), 'stereo', 'a stereo is a stereo skin');
is(JawnOS::Stage::Codes::stage_code_skin('amp'), 'stereo', 'an amp is a stereo skin');
is(JawnOS::Stage::Codes::stage_code_skin('receiver'), 'stereo', 'a receiver is a stereo skin');
is(JawnOS::Stage::Codes::stage_code_skin('TV'), 'tv', 'a TV is a tv skin');
is(JawnOS::Stage::Codes::stage_code_skin('projector'), 'tv', 'a projector is a tv skin');
is(JawnOS::Stage::Codes::stage_code_skin('remote'), 'tv', 'an unknown kind defaults to tv');
is(JawnOS::Stage::Codes::stage_code_skin(''), 'tv', 'an empty kind defaults to tv');

# ---------------------------------------------------------------- LIRC XML

my $xml = <<'XML';
<lircremotes>
  <remote name="DVDP-1000">
    <code name="KEY_POWER"><decoding protocol="NEC" device="32" subdevice="-1" obc="14" hex0="143"/></code>
    <code name="KEY_VOLUMEUP"><decoding protocol="NEC" device="32" subdevice="-1" obc="79" hex0="13"/></code>
    <code name="KEY_MUTE"><decoding protocol="NEC" device="32" subdevice="-1" obc="81" hex0="117"/></code>
    <code name="KEY_1"><decoding protocol="NEC" device="32" subdevice="-1" obc="19" hex0="55"/></code>
    <code name="KEY_PLAY"><decoding protocol="NEC" device="32" subdevice="-1" obc="92" hex0="197"/></code>
    <code name="KEY_RC5"><decoding protocol="RC5" device="0" subdevice="-1" obc="1"/></code>
  </remote>
</lircremotes>
XML

my $lirc = JawnOS::Stage::Codes::stage_code_parse('LIRC', $xml);
is(scalar @{$lirc}, 6, 'the LIRC XML keeps the NEC codes and reads the RC5 code');
is($lirc->[0]{'name'}, 'Power', 'KEY_POWER is Power');
is($lirc->[0]{'address'}, 32, 'the LIRC device is the NEC address');
is($lirc->[0]{'command'}, 14, 'the LIRC obc is the NEC command');
is(button_by_name($lirc, 'Volume Up')->{'command'}, 79, 'KEY_VOLUMEUP is Volume Up');
is(button_by_name($lirc, '1')->{'command'}, 19, 'KEY_1 is the digit 1');
is(button_by_name($lirc, 'Play')->{'command'}, 92, 'KEY_PLAY is Play');
my ($rc5) = grep { ($_->{'raw_name'} // '') eq 'KEY_RC5' } @{$lirc};
ok($rc5, 'a RC5 code is offered');
is($rc5->{'protocol'}, 'RC5', 'with the RC5 protocol');
is($rc5->{'address'}, 0, 'its device is the RC5 system address');
is($rc5->{'command'}, 1, 'its obc is the RC5 command');
is($rc5->{'bits'}, 14, 'RC5 is 14 bits');
is($rc5->{'seq'}, JawnOS::Stage::Remote::stage_ir_rc5_seq(0, 1, 0, 1),
	'and builds the RC5 frame');

# RC5 and RC6 rows in an IRDB CSV and an RC6 LIRC XML row.
{
	my $rc_csv = <<'CSV';
functionname,protocol,device,subdevice,function
POWER,RC5,0,-1,12
VOLUME UP,RC6,4,-1,16
CSV
	my $parsed = JawnOS::Stage::Codes::stage_code_parse('IRDB', $rc_csv);
	is(scalar @{$parsed}, 2, 'the IRDB CSV parses RC5 and RC6 rows');
	my ($r5) = grep { ($_->{'raw_name'} // '') eq 'POWER' } @{$parsed};
	is($r5->{'protocol'}, 'RC5', 'the RC5 row keeps its protocol');
	is($r5->{'address'}, 0, 'with its system address');
	is($r5->{'command'}, 12, 'and command');
	is($r5->{'bits'}, 14, 'RC5 is 14 bits');
	is($r5->{'seq'}, JawnOS::Stage::Remote::stage_ir_rc5_seq(0, 12, 0, 1),
		'and its frame is built');
	my ($r6) = grep { ($_->{'raw_name'} // '') eq 'VOLUME UP' } @{$parsed};
	is($r6->{'protocol'}, 'RC6', 'the RC6 row keeps its protocol');
	is($r6->{'address'}, 4, 'with its control address');
	is($r6->{'command'}, 16, 'and information command');
	is($r6->{'bits'}, 21, 'RC6 is 21 bits');
	is($r6->{'seq'}, JawnOS::Stage::Remote::stage_ir_rc6_seq(4, 16, 0, 1),
		'and its frame is built');
}
{
	my $rc_xml = <<'XML';
<lircd>
  <code name="KEY_POWER"><decoding protocol="RC5" device="0" obc="12"/></code>
  <code name="KEY_MUTE"><decoding protocol="RC6" device="4" obc="16"/></code>
</lircd>
XML
	my $parsed = JawnOS::Stage::Codes::stage_code_parse('LIRC', $rc_xml);
	is(scalar @{$parsed}, 2, 'the LIRC XML parses RC5 and RC6 rows');
	my ($r5) = grep { ($_->{'raw_name'} // '') eq 'KEY_POWER' } @{$parsed};
	is($r5->{'protocol'}, 'RC5', 'the RC5 XML row keeps its protocol');
	is($r5->{'seq'}, JawnOS::Stage::Remote::stage_ir_rc5_seq(0, 12, 0, 1),
		'and builds the RC5 frame');
	my ($r6) = grep { ($_->{'raw_name'} // '') eq 'KEY_MUTE' } @{$parsed};
	is($r6->{'protocol'}, 'RC6', 'the RC6 XML row keeps its protocol');
	is($r6->{'seq'}, JawnOS::Stage::Remote::stage_ir_rc6_seq(4, 16, 0, 1),
		'and builds the RC6 frame');
}

# ------------------------------------------------------------------ catalogue

my $catalog = JawnOS::Stage::Codes::stage_code_catalog();
my %source = map { $_->{'id'} => $_ } @{ $catalog || [] };
ok($source{'toshiba_tv'}, 'the catalogue names the Toshiba TV set');
ok($source{'polaroid_dvp1000'}, 'the catalogue names the Polaroid set');
is($source{'toshiba_tv'}{'source'}, 'IRDB', 'Toshiba comes from IRDB');
is($source{'polaroid_dvp1000'}{'source'}, 'LIRC', 'Polaroid comes from LIRC');
ok(!exists $source{'toshiba_tv'}{'url'}, 'the page gets no fetch URL, only a source id');

# --------------------------------------------------------------- picking

my $picked = JawnOS::Stage::Codes::stage_code_pick($irdb, [ 'Power', 'Volume Up' ]);
is(scalar @{$picked}, 2, 'an explicit name list picks exactly those buttons');
is($picked->[1]{'name'}, 'Volume Up', 'the picked button keeps its handset name');
is(scalar @{ JawnOS::Stage::Codes::stage_code_pick($irdb, []) }, scalar @{$irdb},
	'an empty list takes the whole set');

# ------------------------------------------------- the store and a pasted file

my $schema = read_file("$root/database/schema.sql");
like($schema, qr/create table if not exists stage_code_source/i, 'the source catalogue has a table');
like($schema, qr/create table if not exists stage_remote_code/i, 'the parsed codes have a table');

my $paste = JawnOS::Stage::Codes::stage_code_paste({
	brand => 'Polaroid', kind => 'heatpump', model => 'Test Pump',
	source => 'LIRC', text => $xml,
});
ok($paste->{'ok'}, 'a pasted LIRC file is stored as a source');
is(scalar @{ $paste->{'buttons'} || [] }, 6, 'and its parsed buttons come back');
my $found = JawnOS::Stage::Codes::stage_code_search('Polaroid');
ok((grep { ($_->{'uuid'} // '') eq $paste->{'source'} } @{ $found || [] }),
	'the pasted source is searchable by brand');
my $pump = JawnOS::Stage::Codes::stage_code_search('heatpump');
ok((grep { ($_->{'uuid'} // '') eq $paste->{'source'} } @{ $pump || [] }),
	'and searchable by a device type');
my $again = JawnOS::Stage::Codes::stage_code_source($paste->{'source'});
ok($again->{'ok'}, 'the pasted source reads back from the store');
is(scalar @{ $again->{'buttons'} || [] }, 6, 'without a network call');
my ($power) = grep { $_->{'name'} eq 'Power' } @{ $again->{'buttons'} || [] };
ok($power, 'the stored button keeps its canonical name');

# ------------------------------------------------------- one-press setup

subs::preload('remote_store_add');

my @setup_buttons = (
	{ name => 'Power',     label => 'Power',     canonical => 1, address => 64, command => 18, bits => 32, repeats => 1 },
	{ name => 'Volume Up', label => 'Volume Up', canonical => 1, address => 64, command => 26, bits => 32, repeats => 1 },
	{ name => 'Temp Up',   label => 'Temp Up',   canonical => 1, address => 64, command => 27, bits => 32, repeats => 1 },
	{ name => 'Mode',      label => 'Mode',      canonical => 1, address => 64, command => 29, bits => 32, repeats => 1 },
	{ name => 'HDMI 1',    label => 'HDMI 1',    canonical => 0, address => 64, command => 30, bits => 32, repeats => 1 },
);

{
	my $endpoint = {
		id => 'pico', kind => 'blaster', configured => 1,
		edt => 'edt', chip_id => 'chip', pins => [17],
	};
	my $device;
	local *JawnOS::Stage::Codes::stage_code_source = sub {
		return {
			ok => 1, uuid => 'src_acme', id => 'src_acme',
			brand => 'Acme', kind => 'AC', buttons => \@setup_buttons,
		};
	};
	local *JawnOS::Stage::Remote::stage_ir_endpoint = sub { return $endpoint };
	local *subs::remote_store_add = sub {
		my ($data) = @_;
		return { ok => 1, name => $data->{'name'} };
	};
	local *JawnOS::Stage::Devices::stage_device_get = sub {
		return {
			name => 'Living Room TV',
			remotes => { power => 'Old Power', mute => 'Old Mute' },
		};
	};
	local *JawnOS::Stage::Devices::stage_device_save = sub {
		my ($data) = @_;
		$device = $data;
		return { ok => 1, device => $data };
	};

	my $setup = JawnOS::Stage::Codes::stage_code_setup({
		endpoint => 'pico', source => 'src_acme', device => 'Living Room TV',
	});
	ok($setup->{'ok'}, 'one press sets up the remote');
	is($setup->{'added'}, 4, 'the four probable buttons were imported');
	is(scalar @{ $setup->{'saved'} || [] }, 4, 'and the report names them');
	is($setup->{'brand'}, 'Acme', 'the brand is inferred from the source');
	is($setup->{'skin'}, 'heatpump', 'an AC source gets the heat-pump skin');
	is($setup->{'device'}, 'Living Room TV', 'the named device is reported');

	my $map = $setup->{'map'} || {};
	is($map->{'power'}, 'Acme Power', 'Power maps to the brand-namespaced remote');
	is($map->{'volume_up'}, 'Acme Volume Up', 'Volume Up maps to the brand-namespaced remote');
	is($map->{'temp_up'}, 'Acme Temp Up', 'Temp Up maps to the brand-namespaced remote');
	is($map->{'mode'}, 'Acme Mode', 'Mode maps to the brand-namespaced remote');
	is($map->{'input_hdmi1'}, 'Acme HDMI 1', 'an HDMI 1 source button adds the namespaced input_hdmi1 key');
	ok(!exists $map->{'hdmi_1'}, 'the non-canonical HDMI button is not imported');
	is($setup->{'saved'}[0], 'Acme Power', 'the saved list carries the namespaced name');
	my ($power_button) = grep { $_->{'name'} eq 'Power' } @{ $setup->{'buttons'} || [] };
	ok($power_button, 'the buttons list keeps the source name');
	is($power_button->{'stored'}, 'Acme Power', 'and adds the namespaced stored name');

	ok($device, 'the device was saved');
	is($device->{'name'}, 'Living Room TV', 'under its own name');
	is($device->{'brand'}, 'Acme', 'with the inferred brand');
	is($device->{'skin'}, 'heatpump', 'and skin');
	my $remotes = $device->{'remotes'} || {};
	is($remotes->{'power'}, 'Acme Power', 'the new source wins on a key it provides');
	is($remotes->{'mute'}, 'Old Mute', 'a key the source does not provide is kept');
	is($remotes->{'input_hdmi1'}, 'Acme HDMI 1', 'the input key rides in the saved remotes');
}

# A Sony source stores its SIRC frame, not a NEC one.
{
	my $endpoint = {
		id => 'pico', kind => 'blaster', configured => 1,
		edt => 'edt', chip_id => 'chip', pins => [17],
	};
	my $sony_button = {
		name => 'Power', label => 'Power', canonical => 1,
		protocol => 'SIRC', address => 1, subaddress => 0, command => 21,
		bits => 12, repeats => 1,
		seq => JawnOS::Stage::Remote::stage_ir_sirc_seq(1, 21, 12, 0),
	};
	local *JawnOS::Stage::Codes::stage_code_source = sub {
		return {
			ok => 1, uuid => 'src_sony', id => 'src_sony',
			brand => 'Sony', kind => 'TV', buttons => [$sony_button],
		};
	};
	local *JawnOS::Stage::Remote::stage_ir_endpoint = sub { return $endpoint };
	my @stored;
	local *subs::remote_store_add = sub {
		my ($data) = @_;
		push @stored, $data->{'seq'};
		return { ok => 1, name => $data->{'name'} };
	};
	local *JawnOS::Stage::Devices::stage_device_get = sub {
		return { name => 'Sony TV', remotes => {} };
	};
	local *JawnOS::Stage::Devices::stage_device_save = sub { return { ok => 1 } };

	my $setup = JawnOS::Stage::Codes::stage_code_setup({
		endpoint => 'pico', source => 'src_sony', device => 'Sony TV',
	});
	ok($setup->{'ok'}, 'a Sony source sets up');
	is($setup->{'skin'}, 'tv', 'a TV source gets the TV skin');
	is_deeply($stored[0], $sony_button->{'seq'}, 'the stored sequence is the SIRC frame');
	like($stored[0], qr/^2400,600,/, 'the SIRC leader is stored');
}

# `names` narrows the probable set.
{
	local *JawnOS::Stage::Codes::stage_code_source = sub {
		return {
			ok => 1, uuid => 'src_acme', id => 'src_acme',
			brand => 'Acme', kind => 'AC', buttons => \@setup_buttons,
		};
	};
	local *JawnOS::Stage::Remote::stage_ir_endpoint = sub {
		return { id => 'pico', kind => 'blaster', configured => 1, edt => 'edt', chip_id => 'chip', pins => [17] };
	};
	local *subs::remote_store_add = sub {
		my ($data) = @_;
		return { ok => 1, name => $data->{'name'} };
	};
	my $setup = JawnOS::Stage::Codes::stage_code_setup({
		endpoint => 'pico', source => 'src_acme', names => [ 'Power' ],
	});
	ok($setup->{'ok'}, 'a names list still sets up the remote');
	is($setup->{'added'}, 1, 'and imports only the named button');
	is_deeply($setup->{'map'}, { power => 'Acme Power', input_hdmi1 => 'Acme HDMI 1' },
		'the map is the named button plus the source input keys');
}

# A source with no handset key is refused, not half-imported.
{
	local *JawnOS::Stage::Codes::stage_code_source = sub {
		return {
			ok => 1, uuid => 'src_odd', id => 'src_odd',
			brand => 'Acme', kind => 'AC',
			buttons => [
				{ name => 'Service', label => 'Service', canonical => 0, address => 64, command => 1 },
			],
		};
	};
	local *JawnOS::Stage::Remote::stage_ir_endpoint = sub {
		return { id => 'pico', kind => 'blaster', configured => 1, edt => 'edt', chip_id => 'chip', pins => [17] };
	};
	my $refused = JawnOS::Stage::Codes::stage_code_setup({
		endpoint => 'pico', source => 'src_odd', device => 'Living Room TV',
	});
	ok(!$refused->{'ok'}, 'a source with no handset key is refused');
	is($refused->{'error'},
		'that source has no buttons the handset knows; Add all imports every code',
		'and says why');
}

# Two brands on one emitter: the stored names are namespaced, so a Sony setup
# does not overwrite the Toshiba's Power.
{
	my %store;
	my $endpoint = {
		id => 'pico', kind => 'blaster', configured => 1,
		edt => 'edt', chip_id => 'chip', pins => [17],
	};
	local *JawnOS::Stage::Remote::stage_ir_endpoint = sub { return $endpoint };
	local *subs::remote_store_add = sub {
		my ($data) = @_;
		$store{ $data->{'name'} } = $data->{'seq'};
		return { ok => 1, name => $data->{'name'} };
	};
	for my $brand (qw(Sony Toshiba)) {
		my $current = $brand;
		local *JawnOS::Stage::Codes::stage_code_source = sub {
			return {
				ok => 1, uuid => 'src_' . lc($current), brand => $current, kind => 'TV',
				buttons => [
					{ name => 'Power', label => 'Power', canonical => 1, address => 64, command => 18, bits => 32, repeats => 1 },
				],
			};
		};
		my $setup = JawnOS::Stage::Codes::stage_code_setup({
			endpoint => 'pico', source => 'src_' . lc($current),
		});
		ok($setup->{'ok'}, "the $current setup succeeds");
		is($setup->{'map'}{'power'}, "$current Power", "$current Power is the mapped name");
		is($setup->{'saved'}[0], "$current Power", "$current saves the namespaced name");
	}
	ok($store{'Sony Power'}, 'the Sony Power remote survives');
	ok($store{'Toshiba Power'}, 'and the Toshiba Power remote survives beside it');
	is(scalar keys %store, 2, 'two brands keep two distinct remotes on one endpoint');
}

# A refused device save keeps the import and reports the saved names.
{
	local *JawnOS::Stage::Codes::stage_code_source = sub {
		return {
			ok => 1, uuid => 'src_acme', id => 'src_acme',
			brand => 'Acme', kind => 'AC', buttons => \@setup_buttons,
		};
	};
	local *JawnOS::Stage::Remote::stage_ir_endpoint = sub {
		return { id => 'pico', kind => 'blaster', configured => 1, edt => 'edt', chip_id => 'chip', pins => [17] };
	};
	local *subs::remote_store_add = sub {
		my ($data) = @_;
		return { ok => 1, name => $data->{'name'} };
	};
	local *JawnOS::Stage::Devices::stage_device_get = sub { return undef };
	local *JawnOS::Stage::Devices::stage_device_save = sub {
		return { ok => 0, error => 'a device needs a kind' };
	};
	my $refused = JawnOS::Stage::Codes::stage_code_setup({
		endpoint => 'pico', source => 'src_acme', device => 'Nowhere',
	});
	ok(!$refused->{'ok'}, 'a refused device save is reported');
	is($refused->{'error'}, 'a device needs a kind', 'with the save error');
	is(scalar @{ $refused->{'saved'} || [] }, 4, 'and the imported names still come back');
}

# --------------------------------------------------------------- wiring

my $routes = read_file("$root/lib/JawnOS/Routes/manager_stage.pm");
like($routes, qr{/manager/stage/ir/codes\b.*action_53113}, 'the code catalogue route is registered');
like($routes, qr{/manager/stage/ir/codes/import\b.*action_53114}, 'the code import route is registered');
like($routes, qr{/manager/stage/ir/codes/refresh\b.*action_53115}, 'the brand refresh route is registered');
like($routes, qr{/manager/stage/ir/codes/paste\b.*action_53116}, 'the paste route is registered');
like($routes, qr{/manager/stage/ir/codes/setup\b.*action_53117}, 'the setup route is registered');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_stage.pm");
like($controller, qr/sub action_53113\b/, 'the catalogue action exists');
like($controller, qr/sub action_53114\b/, 'the import action exists');
like($controller, qr/stage_code_source/, 'the catalogue action asks the library');
like($controller, qr/stage_code_import/, 'the import action asks the library');
like($controller, qr/sub action_53115\b/, 'the brand refresh action exists');
like($controller, qr/stage_code_refresh/, 'and asks the library to read the brand');
like($controller, qr/sub action_53116\b/, 'the paste action exists');
like($controller, qr/stage_code_paste/, 'and asks the library to parse the file');
like($controller, qr/sub action_53117\b/, 'the setup action exists');
like($controller, qr/stage_code_setup/, 'and asks the library to set up the remote');

my $js = read_file("$root/public/js/manager/stage_remote.js");
like($js, qr/'stage_remote_handset_wrap'/, 'the page draws a handset');
like($js, qr/'stage_remote_arm'/, 'with a forearm behind it');
like($js, qr/Your watch sends the signal/, 'and says the watch sends the signal');
like($js, qr/data-remote-name/, 'the handset keys carry the stored remote name');
like($js, qr{/manager/stage/ir/codes/import}, 'the library imports through the route');
like($js, qr{/manager/stage/ir/codes/refresh}, 'the library can find a brand online');
like($js, qr{/manager/stage/ir/codes/paste}, 'and can paste a code file');
like($js, qr/stageRemoteSearch/, 'the library has a search');
like($js, qr/stageRemoteRefreshBrand/, 'and an online brand lookup');
like($js, qr/stageRemotePastePanel/, 'and a paste panel');
like($js, qr/Learn a button/, 'the Pico learn bench has its button');
like($js, qr/stageRemoteLearnPoll/, 'the learn bench waits for the capture');
like($js, qr/stageRemoteLearnCaptureForm/, 'and names the capture');
like($js, qr/Vol/, 'volume is a rocker on the handset');
like($js, qr/Channel Up/, 'channels are a rocker on the handset');

my $template = read_file("$root/templates/apps/stage.html.ep");
like($template, qr/#stage \.stage_remote_handset_wrap/, 'the handset wrap is scoped to Stage');
like($template, qr/#stage \.stage_remote_arm/, 'the forearm is scoped to Stage');
like($template, qr/#stage \.stage_remote_library/, 'the library is scoped to Stage');
like($template, qr/#stage \.stage_remote_learn_panel/, 'the learn bench is scoped to Stage');
like($template, qr/stage_device_relay_input/, 'the device editor can name a relay host');

my $remote = read_file("$root/lib/JawnOS/Stage/Remote.pm");
like($remote, qr/relay_host/, 'the watch endpoint carries a relay host');
my $driver = read_file("$root/lib/JawnOS/Stage/Driver.pm");
like($driver, qr/relay_host/, 'the IR driver hands the relay host to the sender');
my $remotes = read_file("$root/lib/JawnOS/Domain/Remotes.pm");
like($remotes, qr/sub remote_relay_send/, 'the sender can relay to a peer');
like($remotes, qr{/manager/ble/relay}, 'through the signed BLE relay route');
my $editor_js = read_file("$root/public/js/manager/stage/03_device_editor.js");
like($editor_js, qr/relay_host/, 'the device editor saves the relay host');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/right hand/, 'the help topic mentions the right hand');
like($help, qr/Find brand online/, 'and the online brand lookup');
like($help, qr/Bluetooth relay/, 'and the phone relay');
like($help, qr/Learn a button/, 'and the Pico learn button');

# ------------------------------------------------------------------- parse

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 1 unless defined $node && length $node && -x $node;
	my $out = `"$node" --check "$root/public/js/manager/stage_remote.js" 2>&1`;
	is($?, 0, 'node --check accepts the Remote script') or diag($out);
}

done_testing();
