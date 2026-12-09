# tests-for: lib/JawnOS/Stage/Codes.pm lib/JawnOS/Controller/manager_stage.pm lib/JawnOS/Routes/manager_stage.pm lib/JawnOS/Domain/Remotes.pm lib/JawnOS/Stage/Remote.pm lib/JawnOS/Stage/Driver.pm lib/JawnOS/Domain/Migrations.pm database/schema.sql public/js/manager/stage_remote.js public/js/manager/stage/03_device_editor.js templates/apps/stage.html.ep perl/help/topics_apps.pl
# covers:    The Stage online remote-code library and the Remote pill's handset:
#            the IRDB CSV and LIRC XML parsers map a source's own button names to
#            the handset's canonical names and to a NEC address/command, the
#            catalogue names Toshiba and Polaroid without a network call, the
#            chosen-button picker honours an explicit list, the two new routes and
#            controller actions exist, the page draws a right-hand handset with a
#            watch behind it, the library and Pico-learn flows are wired to the
#            routes, and the help topic describes them.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use JawnOS::Stage::Codes ();

my $root = root();

sub button_by_name {
	my ($buttons, $name) = @_;
	for my $button ( @{ $buttons || [] } ) {
		return $button if ($button->{'name'} // '') eq $name;
	}
	return undef;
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
is(scalar @{$lirc}, 5, 'the LIRC XML keeps the NEC codes and drops another protocol');
is($lirc->[0]{'name'}, 'Power', 'KEY_POWER is Power');
is($lirc->[0]{'address'}, 32, 'the LIRC device is the NEC address');
is($lirc->[0]{'command'}, 14, 'the LIRC obc is the NEC command');
is(button_by_name($lirc, 'Volume Up')->{'command'}, 79, 'KEY_VOLUMEUP is Volume Up');
is(button_by_name($lirc, '1')->{'command'}, 19, 'KEY_1 is the digit 1');
is(button_by_name($lirc, 'Play')->{'command'}, 92, 'KEY_PLAY is Play');
ok(!button_by_name($lirc, 'KEY_RC5'), 'a non-NEC code is not offered');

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
is(scalar @{ $paste->{'buttons'} || [] }, 5, 'and its parsed buttons come back');
my $found = JawnOS::Stage::Codes::stage_code_search('Polaroid');
ok((grep { ($_->{'uuid'} // '') eq $paste->{'source'} } @{ $found || [] }),
	'the pasted source is searchable by brand');
my $pump = JawnOS::Stage::Codes::stage_code_search('heatpump');
ok((grep { ($_->{'uuid'} // '') eq $paste->{'source'} } @{ $pump || [] }),
	'and searchable by a device type');
my $again = JawnOS::Stage::Codes::stage_code_source($paste->{'source'});
ok($again->{'ok'}, 'the pasted source reads back from the store');
is(scalar @{ $again->{'buttons'} || [] }, 5, 'without a network call');
my ($power) = grep { $_->{'name'} eq 'Power' } @{ $again->{'buttons'} || [] };
ok($power, 'the stored button keeps its canonical name');

# --------------------------------------------------------------- wiring

my $routes = read_file("$root/lib/JawnOS/Routes/manager_stage.pm");
like($routes, qr{/manager/stage/ir/codes\b.*action_53113}, 'the code catalogue route is registered');
like($routes, qr{/manager/stage/ir/codes/import\b.*action_53114}, 'the code import route is registered');
like($routes, qr{/manager/stage/ir/codes/refresh\b.*action_53115}, 'the brand refresh route is registered');
like($routes, qr{/manager/stage/ir/codes/paste\b.*action_53116}, 'the paste route is registered');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_stage.pm");
like($controller, qr/sub action_53113\b/, 'the catalogue action exists');
like($controller, qr/sub action_53114\b/, 'the import action exists');
like($controller, qr/stage_code_source/, 'the catalogue action asks the library');
like($controller, qr/stage_code_import/, 'the import action asks the library');
like($controller, qr/sub action_53115\b/, 'the brand refresh action exists');
like($controller, qr/stage_code_refresh/, 'and asks the library to read the brand');
like($controller, qr/sub action_53116\b/, 'the paste action exists');
like($controller, qr/stage_code_paste/, 'and asks the library to parse the file');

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
